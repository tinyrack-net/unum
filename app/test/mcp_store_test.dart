import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/device/mcp_store.dart';

void main() {
  test('MCP settings are private, pairing-scoped and never rewritten', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final store = McpStore(dir);
    final a = await store.prepare('token-a');
    final b = await store.prepare('token-b');
    expect(a, isNot(b));
    expect(a, isNot(contains('token-a')));
    expect(File(a).existsSync(), isFalse);
    if (!Platform.isWindows) expect(dir.statSync().mode & 63, 0);
    final raw = jsonEncode({
      'mcpServers': {
        'fixture': {'command': 'local'},
      },
      'cachedTools': [],
    });
    File(a).writeAsStringSync(raw);
    final catalog = File(a.replaceFirst(RegExp(r'\.json$'), '.catalog.json'))..writeAsStringSync('stale');
    expect(await store.prepare('token-a'), a);
    expect(File(a).readAsStringSync(), raw);
    expect(catalog.readAsStringSync(), 'stale');
    expect(File(b).existsSync(), isFalse);
  });
}
