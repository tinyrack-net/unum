import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// A pairing owns its launch settings; a new pairing never inherits commands.
class McpStore {
  McpStore(this.directory);
  final Directory directory;

  String _digest(String input) => sha256.convert(utf8.encode(input)).toString();
  String _base(String token) => p.join(directory.path, _digest('unum-local-mcp:$token'));

  // A missing or mismatched catalog must not trigger discovery on startup.
  String? read(String token) {
    final base = _base(token);
    final settings = File('$base.json');
    if (!settings.existsSync()) return null;
    final raw = settings.readAsStringSync();
    final config = jsonDecode(raw) as Map;
    final catalog = File('$base.catalog.json');
    final cache = catalog.existsSync() ? jsonDecode(catalog.readAsStringSync()) as Map : {};
    return jsonEncode({
      'mcpServers': config['mcpServers'],
      'cachedTools': cache['revision'] == _digest(raw) ? cache['tools'] : [],
    });
  }

  Future<void> save(String token, Map servers, List tools) async {
    final base = _base(token);
    await directory.create(recursive: true);
    await _restrict(directory.path, '700');
    final raw = const JsonEncoder.withIndent('  ').convert({'mcpServers': servers});
    await _replace('$base.catalog.json', jsonEncode({'revision': _digest(raw), 'tools': tools}));
    await _replace('$base.json', raw);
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
