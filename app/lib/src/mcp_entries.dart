import 'dart:convert';

import 'core_client.dart';
import 'l10n/localization.dart';

/// What a person needs to know about a service, regardless of where it runs.
enum McpState { connected, attention, error, off, unavailable, checking }

/// One row of Settings → MCP: a server-side (internet) service or a command
/// configured in a connected environment.
class McpEntry {
  McpEntry.remote(McpServerInfo this.server)
    : id = server.id,
      title = server.title,
      name = server.name,
      env = null,
      local = null,
      legacy = false,
      toolNames = [for (final t in server.tools) t.name];

  McpEntry.local(EnvInfo this.env, LocalMcpServer this.local)
    : id = localId(env.name, local.name),
      title = local.name,
      name = local.name,
      server = null,
      legacy = false,
      toolNames = env.mcpTools[local.name] ?? local.toolNames ?? const [];

  /// Reported by an envd that cannot be managed through the server.
  McpEntry.legacy(EnvInfo this.env, this.name, this.toolNames)
    : id = localId(env.name, name),
      title = name,
      server = null,
      local = null,
      legacy = true;

  final String id, title, name;
  final McpServerInfo? server;
  final EnvInfo? env;
  final LocalMcpServer? local;
  final List<String> toolNames;
  final bool legacy;

  bool get isLocal => env != null;

  /// The environment is connected, turned on and accepts settings changes.
  bool get manageable {
    final e = env;
    return e == null || (!legacy && e.enabled && e.state == 'connected' && e.mcpConfig);
  }

  McpState get state {
    if (server case final s?) {
      return switch (s.status) {
        'connected' => McpState.connected,
        'needs_auth' => McpState.attention,
        'disabled' => McpState.off,
        _ => McpState.error,
      };
    }
    if (local?.state == 'off') return McpState.off;
    final e = env!;
    if (!e.enabled || e.state != 'connected') return McpState.unavailable;
    return switch (local?.state) {
      'error' => McpState.error,
      'unchecked' => McpState.checking,
      _ => McpState.connected,
    };
  }

  /// Like [state], but a service that is off reports its last check: turning it
  /// off only hides it from the agent. [McpState.off] means it was not checked.
  McpState get connection {
    if (state != McpState.off) return state;
    if (server case final s?) {
      return switch (s.connection) {
        'connected' => McpState.connected,
        'needs_auth' => McpState.attention,
        _ => s.lastError == null ? McpState.off : McpState.error,
      };
    }
    if (local?.error != null) return McpState.error;
    return local?.toolNames == null ? McpState.off : McpState.connected;
  }

  bool get enabled => server?.enabled ?? local?.state != 'off';
  bool get needsAttention => state == McpState.attention || state == McpState.error;
  int get toolCount => server?.tools.length ?? local?.toolNames?.length ?? local?.tools ?? toolNames.length;
  String? get error => server?.lastError ?? local?.error;

  /// Environment names never contain `~`, so the first one separates the server name.
  static String localId(String env, String name) => '$env~$name';
  static (String, String)? parseId(String id) {
    final i = id.indexOf('~');
    return i < 1 ? null : (id.substring(0, i), id.substring(i + 1));
  }
}

/// Problems first, then by name.
List<McpEntry> mcpEntries(List<McpServerInfo> servers, List<EnvInfo> envs) {
  final out = [for (final s in servers) McpEntry.remote(s)];
  for (final e in envs) {
    if (e.mcpServers.isNotEmpty) {
      out.addAll([for (final s in e.mcpServers) McpEntry.local(e, s)]);
    } else if (!e.mcpConfig) {
      out.addAll([for (final t in e.mcpTools.entries) McpEntry.legacy(e, t.key, t.value)]);
    }
  }
  int rank(McpEntry x) => x.needsAttention ? 0 : 1;
  out.sort((a, b) {
    final r = rank(a) - rank(b);
    return r != 0 ? r : a.title.toLowerCase().compareTo(b.title.toLowerCase());
  });
  return out;
}

// Pasted text ------------------------------------------------------------------

sealed class McpPaste {
  const McpPaste();
}

class PastedUrl extends McpPaste {
  const PastedUrl(this.url);
  final String url;
}

class PastedCommand extends McpPaste {
  const PastedCommand(this.command, this.args, this.env);
  final String command;
  final List<String> args;
  final Map<String, String> env;
}

/// Normalized `mcpServers` entries. An unnamed single entry uses the key ''.
class PastedServers extends McpPaste {
  const PastedServers(this.servers);
  final Map<String, Map<String, dynamic>> servers;
}

final _assignment = RegExp(r'^([A-Za-z_][A-Za-z0-9_]*)=(.*)$', dotAll: true);
final variableName = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

/// Recognizes an address, a command line or an `mcpServers` JSON document.
McpPaste? parseMcpPaste(String text) {
  final t = text.trim();
  if (t.isEmpty) return null;
  if (t.startsWith('{') || t.startsWith('"')) {
    for (final candidate in [t, '{$t}']) {
      try {
        final servers = _servers(jsonDecode(candidate));
        return servers == null || servers.isEmpty ? null : PastedServers(servers);
      } on FormatException {
        continue;
      }
    }
    return null;
  }
  if (!t.contains(RegExp(r'\s'))) {
    final uri = Uri.tryParse(t);
    if (uri != null && (uri.scheme == 'https' || uri.scheme == 'http') && uri.host.isNotEmpty) {
      return PastedUrl(t);
    }
  }
  final words = splitCommandLine(t);
  if (words == null) return null;
  final env = <String, String>{};
  while (words.isNotEmpty) {
    final m = _assignment.firstMatch(words.first);
    if (m == null) break;
    env[m[1]!] = m[2]!;
    words.removeAt(0);
  }
  if (words.isEmpty) return null;
  return PastedCommand(words.first, words.sublist(1), env);
}

Map<String, Map<String, dynamic>>? _servers(Object? v) {
  if (v is! Map) return null;
  for (final key in const ['mcpServers', 'servers']) {
    if (v[key] is Map) return _servers(v[key]);
  }
  if (v['mcp'] is Map && (v['mcp'] as Map)['servers'] is Map) return _servers((v['mcp'] as Map)['servers']);
  if (_config(v) case final single?) return {'': single};
  final out = <String, Map<String, dynamic>>{};
  for (final e in v.entries) {
    final c = _config(e.value);
    if (c == null || e.key is! String) return null;
    out[e.key as String] = c;
  }
  return out;
}

/// Keep only the fields envd understands, so a config from another client is accepted.
Map<String, dynamic>? _config(Object? v) {
  if (v is! Map) return null;
  final command = v['command'], url = v['url'] ?? v['serverUrl'];
  if (command is! String && url is! String) return null;
  final args = v['args'], env = v['env'], cwd = v['cwd'];
  return {
    if (url is String) 'url': url else 'command': command,
    if (url is! String && args is List) 'args': [for (final a in args) '$a'],
    if (url is! String && env is Map && env.isNotEmpty)
      'env': {for (final e in env.entries) '${e.key}': '${e.value}'},
    if (url is! String && cwd is String && cwd.isNotEmpty) 'cwd': cwd,
    if (v['disabled'] == true || v['enabled'] == false) 'enabled': false,
  };
}

/// POSIX-like word splitting. Backslashes only escape quotes, spaces and
/// backslashes, so Windows paths survive. Returns null for an open quote.
List<String>? splitCommandLine(String text) {
  final words = <String>[];
  final word = StringBuffer();
  var started = false;
  String? quote;
  for (var i = 0; i < text.length; i++) {
    final c = text[i];
    if (quote != null) {
      if (c == quote) {
        quote = null;
      } else if (c == r'\' && quote == '"' && i + 1 < text.length && r'"\'.contains(text[i + 1])) {
        word.write(text[++i]);
      } else {
        word.write(c);
      }
    } else if (c == '"' || c == "'") {
      quote = c;
      started = true;
    } else if (c == r'\' && i + 1 < text.length && " \"'\\".contains(text[i + 1])) {
      word.write(text[++i]);
      started = true;
    } else if (c.trim().isEmpty) {
      if (started) words.add(word.toString());
      word.clear();
      started = false;
    } else {
      word.write(c);
      started = true;
    }
  }
  if (quote != null) return null;
  if (started) words.add(word.toString());
  return words;
}

const _runners = {
  'npx',
  'uvx',
  'bunx',
  'pipx',
  'pnpx',
  'deno',
  'docker',
  'pnpm',
  'yarn',
  'bun',
  'uv',
  'python',
  'python3',
  'node',
};

/// A short name for a pasted server, e.g. `filesystem` or `Notion`.
String suggestMcpName({String? url, String? command, List<String> args = const []}) {
  if (url != null) {
    final host = Uri.tryParse(url)?.host ?? '';
    final parts = host
        .split('.')
        .where((p) => p.isNotEmpty && !const {'mcp', 'api', 'www', 'app'}.contains(p))
        .toList();
    final word = parts.length > 1 ? parts[parts.length - 2] : (parts.firstOrNull ?? '');
    return word.isEmpty ? '' : '${word[0].toUpperCase()}${word.substring(1)}';
  }
  if (command == null || command.isEmpty) return '';
  var base = command
      .split(RegExp(r'[\\/]'))
      .last
      .replaceFirst(RegExp(r'\.(exe|cmd|bat|js|py)$', caseSensitive: false), '');
  if (_runners.contains(base.toLowerCase())) {
    final package = args
        .where((a) => !a.startsWith('-') && !const {'run', 'exec', 'dlx', 'x', '-m'}.contains(a))
        .firstOrNull;
    if (package != null) base = package;
  }
  // `@scope/name@version`: the package name, or the scope for `@playwright/mcp`.
  final package = base.replaceFirst(RegExp(r'(?<=.)@[^@/]*$'), '').split('/');
  String strip(String v) => v
      .replaceFirst(RegExp(r'^@'), '')
      .replaceFirst(RegExp(r'^(mcp-server-|server-|mcp-)'), '')
      .replaceFirst(RegExp(r'(-mcp-server|-mcp|-server)$'), '');
  var name = strip(package.last);
  if ((name.isEmpty || const {'mcp', 'server'}.contains(name.toLowerCase())) && package.length > 1) {
    name = strip(package[package.length - 2]);
  }
  return (name.isEmpty ? base : name).toLowerCase();
}

// Errors -----------------------------------------------------------------------

enum McpField { name, url, command, folder, variables }

/// A plain sentence for a raw envd or server error, and the field to check.
(String, McpField?) explainMcpError(AppLocalizations l, String raw) {
  final text = raw.toLowerCase();
  // Keep compatibility with envd versions returning only the OS message.
  if (text.contains('mcp_untrusted_mount_point') ||
      text.contains('os error 448') ||
      text.contains('untrusted mount point')) {
    return (l.mcpMount, text.contains('mcp_cwd_invalid') ? McpField.folder : McpField.command);
  }
  if (text.contains('mcp_cwd_invalid')) return (l.mcpBadFolder, McpField.folder);
  if (text.contains('mcp_path_not_found') || text.contains('mcp_command_not_found')) {
    return (l.mcpBadCommand, McpField.command);
  }
  if (text.contains('command or folder not found')) return (l.mcpErrorNotFound, McpField.command);
  if (text.contains('no response within')) return (l.mcpErrorTimeout, null);
  if (text.contains('permission denied')) return (l.mcpErrorPermission, McpField.command);
  if (text.contains('environment variable') || text.contains('environment reference')) {
    return (l.mcpErrorVariables, McpField.variables);
  }
  if (text.contains('http 401') || text.contains('http 403') || text.contains('unauthorized')) {
    return (l.mcpErrorAuth, null);
  }
  if (text.contains('invalid server name')) return (l.mcpErrorName, McpField.name);
  if (text.contains('supports commands only')) return (l.mcpErrorWslUrl, McpField.url);
  return (l.mcpErrorGeneric, null);
}
