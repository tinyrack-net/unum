import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/device/mcp_store.dart';

void main() {
  test('MCP settings are private, pairing-scoped and upgraded once', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final store = McpStore(dir);
    final a = await store.prepare('token-a');
    final b = await store.prepare('token-b', legacy: '{"mcpServers":{"x":{"command":"y"}}}');
    expect(a, isNot(b));
    expect(a, isNot(contains('token-a')));
    expect(File(a).existsSync(), isFalse);
    expect(jsonDecode(File(b).readAsStringSync())['mcpServers']['x']['command'], 'y');
    if (!Platform.isWindows) {
      expect(dir.statSync().mode & 63, 0);
      expect(File(b).statSync().mode & 63, 0);
    }

    // Former layout: settings and a separate catalog keyed by the settings digest.
    final raw = jsonEncode({
      'mcpServers': {
        'fixture': {'command': 'private-command'},
      },
    });
    File(a).writeAsStringSync(raw);
    final catalog = File(a.replaceFirst(RegExp(r'\.json$'), '.catalog.json'));
    catalog.writeAsStringSync(
      jsonEncode({
        'revision': sha256.convert(utf8.encode(raw)).toString(),
        'tools': [
          {'server': 'fixture', 'name': 't'},
        ],
      }),
    );
    expect(await store.prepare('token-a'), a);
    expect(jsonDecode(File(a).readAsStringSync())['cachedTools'], hasLength(1));
    expect(catalog.existsSync(), isFalse);

    // A stale catalog is dropped, not merged.
    File(a).writeAsStringSync(raw);
    catalog.writeAsStringSync(jsonEncode({'revision': 'other', 'tools': []}));
    await store.prepare('token-a', legacy: '{"ignored":true}');
    expect(jsonDecode(File(a).readAsStringSync()), jsonDecode(raw));
  });
}
