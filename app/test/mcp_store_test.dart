import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/device/mcp_store.dart';

void main() {
  test('MCP settings are private, pairing-scoped and separate from public tools', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final store = McpStore(dir);
    const servers = {
      'fixture': {
        'command': 'private-command',
        'env': {'TOKEN': r'${env:TEST}'},
      },
    };
    await store.save('token-a', servers, [
      {'server': 'fixture'},
    ]);
    expect(store.read('token-b'), isNull);
    expect(jsonDecode(store.read('token-a')!)['mcpServers'], servers);
    final files = dir.listSync().whereType<File>().toList();
    expect(files, hasLength(2));
    for (final file in files) {
      expect(file.path, isNot(contains('token-a')));
      if (!Platform.isWindows) expect(file.statSync().mode & 63, 0);
      if (file.path.endsWith('.catalog.json')) {
        expect(file.readAsStringSync(), isNot(contains('private-command')));
      } else {
        file.writeAsStringSync('{}');
      }
    }
    expect(jsonDecode(store.read('token-a')!)['cachedTools'], isEmpty);
    await store.save('token-a', {}, []);
    expect(jsonDecode(store.read('token-a')!)['mcpServers'], isEmpty);
  });
}
