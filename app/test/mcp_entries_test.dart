import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/mcp_entries.dart';

McpServerInfo remote(String id, String title, String status) => McpServerInfo.fromJson({
  'id': id,
  'name': id,
  'title': title,
  'url': 'https://$id.invalid/mcp',
  'auth': 'none',
  'enabled': status != 'disabled',
  'source': 'user',
  'status': status,
  'tools': [],
});

EnvInfo env(
  String name, {
  bool connected = true,
  bool config = true,
  List<Map<String, Object>> servers = const [],
  Map<String, List<String>> tools = const {},
}) => EnvInfo.fromJson({
  'name': name,
  'state': connected ? 'connected' : 'disconnected',
  'mcp_config': config,
  'mcp_servers': servers,
  'mcp_tools': tools,
});

void main() {
  group('entries', () {
    test('one flat list: problems first, then by title', () {
      final entries = mcpEntries(
        [remote('a', 'Notion', 'connected'), remote('b', 'Linear', 'needs_auth')],
        [
          env(
            'studio',
            servers: [
              {'name': 'filesystem', 'state': 'ready', 'tools': 3},
              {'name': 'github', 'state': 'error', 'error': 'Command or folder not found'},
              {'name': 'browser', 'state': 'off'},
            ],
          ),
        ],
      );
      expect(entries.map((e) => e.title), ['github', 'Linear', 'browser', 'filesystem', 'Notion']);
      final github = entries.first;
      expect(github.id, 'studio~github');
      expect(github.state, McpState.error);
      expect(github.manageable, isTrue);
      expect(entries[2].enabled, isFalse);
      expect(entries[3].toolCount, 3);
    });

    test('an offline environment keeps its last list but cannot be changed', () {
      final entry = mcpEntries(const [], [
        env(
          'studio',
          connected: false,
          servers: [
            {'name': 'filesystem', 'state': 'ready', 'tools': 3},
          ],
        ),
      ]).single;
      expect(entry.state, McpState.unavailable);
      expect(entry.manageable, isFalse);
      expect(entry.needsAttention, isFalse);
    });

    test('an older envd shows its tools as read-only entries', () {
      final entry = mcpEntries(const [], [
        env(
          'old',
          config: false,
          tools: {
            'echo': ['say'],
          },
        ),
      ]).single;
      expect(entry.legacy, isTrue);
      expect(entry.manageable, isFalse);
      expect(entry.toolNames, ['say']);
    });

    test('ids split at the first ~', () {
      expect(McpEntry.parseId(McpEntry.localId('studio', 'a~b')), ('studio', 'a~b'));
      expect(McpEntry.parseId('remote-id'), isNull);
      expect(McpEntry.parseId('~x'), isNull);
    });
  });

  group('paste', () {
    test('an address', () {
      expect((parseMcpPaste(' https://mcp.notion.com/mcp ') as PastedUrl).url, 'https://mcp.notion.com/mcp');
      expect(parseMcpPaste('ftp://example.com'), isA<PastedCommand>());
    });

    test('a command line with leading variables and quoted arguments', () {
      final c = parseMcpPaste('TOKEN=abc DEBUG=1 npx -y "@scope/my server" --root=\'/a b\'') as PastedCommand;
      expect(c.env, {'TOKEN': 'abc', 'DEBUG': '1'});
      expect(c.command, 'npx');
      expect(c.args, ['-y', '@scope/my server', '--root=/a b']);
      expect(parseMcpPaste('npx "open'), isNull);
      expect(parseMcpPaste('A=1'), isNull);
    });

    test('Windows paths keep their backslashes', () {
      expect(splitCommandLine(r'C:\Tools\mcp.exe --dir "C:\Program Files\x"'), [
        r'C:\Tools\mcp.exe',
        '--dir',
        r'C:\Program Files\x',
      ]);
      expect(splitCommandLine(r'a\ b "say \"hi\""'), ['a b', 'say "hi"']);
    });

    test('mcpServers documents from other clients', () {
      final s = parseMcpPaste('''
{"mcpServers": {
  "fs": {"command": "npx", "args": ["-y", 1], "env": {"A": "b"}, "cwd": "/w", "type": "stdio", "disabled": true},
  "web": {"serverUrl": "https://x.invalid/mcp", "args": ["ignored"]}
}}''') as PastedServers;
      expect(s.servers, {
        'fs': {
          'command': 'npx',
          'args': ['-y', '1'],
          'env': {'A': 'b'},
          'cwd': '/w',
          'enabled': false,
        },
        'web': {'url': 'https://x.invalid/mcp'},
      });
      expect((parseMcpPaste('{"mcp": {"servers": {"a": {"command": "a"}}}}') as PastedServers).servers.keys, [
        'a',
      ]);
      expect((parseMcpPaste('"a": {"command": "a"}') as PastedServers).servers.keys, ['a']);
      expect((parseMcpPaste('{"command": "a"}') as PastedServers).servers.keys, ['']);
      expect(parseMcpPaste('{"a": 1}'), isNull);
      expect(parseMcpPaste('{broken'), isNull);
    });
  });

  test('suggested names', () {
    expect(suggestMcpName(url: 'https://mcp.notion.com/mcp'), 'Notion');
    expect(suggestMcpName(url: 'https://api.github.com'), 'Github');
    expect(
      suggestMcpName(command: 'npx', args: ['-y', '@modelcontextprotocol/server-filesystem', '/w']),
      'filesystem',
    );
    expect(suggestMcpName(command: 'npx', args: ['@playwright/mcp@latest']), 'playwright');
    expect(suggestMcpName(command: 'uvx', args: ['mcp-server-git']), 'git');
    expect(suggestMcpName(command: r'C:\Tools\github-mcp-server.exe', args: ['stdio']), 'github');
    expect(suggestMcpName(command: 'python3', args: ['-m', 'notes_mcp']), 'notes_mcp');
    expect(suggestMcpName(), '');
  });

  test('errors in plain words, pointing at the field', () {
    final l = lookupAppLocalizations(const Locale('en'));
    expect(explainMcpError(l, 'x: Command or folder not found: foo'), (l.mcpErrorNotFound, McpField.command));
    expect(explainMcpError(l, 'No response within 15 seconds').$2, isNull);
    expect(explainMcpError(l, 'Invalid MCP environment variable').$2, McpField.variables);
    expect(explainMcpError(l, 'Invalid server name').$2, McpField.name);
    expect(explainMcpError(l, 'WSL supports commands only, not URLs').$2, McpField.url);
    expect(explainMcpError(l, 'HTTP 401').$1, l.mcpErrorAuth);
    expect(explainMcpError(l, 'MCP_UNTRUSTED_MOUNT_POINT'), (l.mcpMount, McpField.command));
    expect(explainMcpError(l, 'Windows (os error 448)'), (l.mcpMount, McpField.command));
    expect(explainMcpError(l, 'MCP_CWD_INVALID'), (l.mcpBadFolder, McpField.folder));
    expect(explainMcpError(l, 'MCP_PATH_NOT_FOUND'), (l.mcpBadCommand, McpField.command));
    expect(explainMcpError(l, 'boom').$1, l.mcpErrorGeneric);
  });
}
