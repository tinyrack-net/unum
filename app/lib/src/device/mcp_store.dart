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

  /// envd alone owns the file. Opening a pairing must never rewrite it.
  Future<String> prepare(String token) async {
    await directory.create(recursive: true);
    if (!Platform.isWindows && (await Process.run('/bin/chmod', ['700', directory.path])).exitCode != 0) {
      throw const FileSystemException('Cannot secure local MCP settings');
    }
    return '${_base(token)}.json';
  }
}
