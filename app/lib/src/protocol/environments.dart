part of '../core_client.dart';

class WslOrigin {
  const WslOrigin(this.parentEnv, this.distribution, this.version);
  WslOrigin.fromJson(Map<String, dynamic> j)
    : this(j['parent_env'] as String, j['distribution'] as String, j['version'] as int);
  final String parentEnv;
  final String distribution;
  final int version;
  Map<String, dynamic> toJson() => {
    'parent_env': parentEnv,
    'distribution': distribution,
    'version': version,
  };
}

/// Mirrors `unum_proto::envd::LocalServer`.
class LocalMcpServer {
  LocalMcpServer.fromJson(Map<String, dynamic> j)
    : name = j['name'] as String,
      transport = j['transport'] as String? ?? 'stdio',
      state = j['state'] as String,
      tools = j['tools'] as int? ?? 0,
      error = j['error'] as String?,
      toolNames = (j['tool_names'] as List?)?.cast<String>();
  final String name;

  /// Tools found while the server is off. Null when it was not checked.
  final List<String>? toolNames;

  /// `stdio` or `http`.
  final String transport;

  /// `ready`, `off`, `error` or `unchecked`.
  final String state;
  final int tools;
  final String? error;
}

/// Mirrors `unum_proto::envd::LocalMcpConfig`: launch settings with their states.
class LocalMcpConfig {
  LocalMcpConfig.fromJson(Map<String, dynamic> j)
    : servers = Map<String, dynamic>.from(j['servers'] as Map),
      status = [for (final s in j['status'] as List) LocalMcpServer.fromJson(s as Map<String, dynamic>)],
      supportsDisabledSave = j['supports_disabled_save'] == true,
      writable = j['writable'] as bool,
      path = j['path'] as String?;

  /// `mcpServers` entries.
  final Map<String, dynamic> servers;
  final List<LocalMcpServer> status;
  final bool writable, supportsDisabledSave;
  final String? path;
}

class EnvInfo {
  final Map<String, List<String>> mcpTools;

  /// Last reported local MCP servers, also while offline.
  final List<LocalMcpServer> mcpServers;

  /// The connected envd accepts MCP settings changes.
  final bool mcpConfig;
  final WslOrigin? wsl;
  final String? home;
  final bool createDir;
  final bool enabled;
  final String displayName;
  final String description;
  EnvInfo.fromJson(Map<String, dynamic> j)
    : mcpTools = (j['mcp_tools'] as Map<String, dynamic>? ?? {}).map(
        (k, v) => MapEntry(k, (v as List).cast<String>()),
      ),
      mcpServers = [
        for (final s in j['mcp_servers'] as List? ?? const [])
          LocalMcpServer.fromJson(s as Map<String, dynamic>),
      ],
      mcpConfig = j['mcp_config'] == true,
      wsl = j['wsl'] == null ? null : WslOrigin.fromJson(j['wsl'] as Map<String, dynamic>),
      displayName = (j['display_name'] ?? j['name']) as String,
      description = j['description'] as String? ?? '',
      home = j['home'] as String?,
      createDir = j['create_dir'] == true,
      enabled = j['enabled'] as bool? ?? true,
      name = j['name'] as String,
      state = j['state'] as String,
      hostname = j['hostname'] as String?,
      os = j['os'] as String?;

  final String name;
  final String? os;

  /// `connected` or `disconnected`, based on the current envd connection.
  final String state;
  final String? hostname;
}

class CreatedEnv {
  const CreatedEnv(this.env, this.pairingToken);
  final EnvInfo env;
  final String pairingToken;
}

List<String> _origins(Map<String, dynamic> json) {
  final values = json['origins'];
  if (values is! List || values.any((value) => value is! String)) {
    throw const FormatException('Expected origins to be an array of strings');
  }
  return values.cast<String>();
}

// Ranking is a convenience, never a grant. Keep exact origin matches ahead of
// other compatible accounts; never pick one on behalf of the owner.
List<SecretInfo> vaultChoices(
  Iterable<SecretInfo> secrets, {
  String? kind,
  List<String> origins = const [],
  List<String> fields = const [],
}) {
  final choices = secrets
      .where((s) => (kind == null || s.kind == kind) && fields.every(s.fields.contains))
      .toList();
  int score(SecretInfo s) {
    final index = s.origins.indexWhere(origins.contains);
    return index < 0 ? -0x7fffffff : -index;
  }

  return choices..sort((a, b) {
    var order = score(b).compareTo(score(a));
    if (order == 0) {
      order = (b.lastUsedAt?.millisecondsSinceEpoch ?? -1).compareTo(
        a.lastUsedAt?.millisecondsSinceEpoch ?? -1,
      );
    }
    if (order == 0) order = b.updatedAt.compareTo(a.updatedAt);
    if (order == 0) order = a.name.toLowerCase().compareTo(b.name.toLowerCase());
    return order == 0 ? a.id.compareTo(b.id) : order;
  });
}

/// Metadata of a vault secret. Never holds a value.
class SecretInfo {
  SecretInfo.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      kind = j['kind'] as String,
      name = j['name'] as String,
      origins = _origins(j),
      fields = (j['fields'] as List).cast<String>(),
      createdAt = DateTime.fromMillisecondsSinceEpoch(((j['created_at'] ?? j['updated_at']) as int) * 1000),
      updatedAt = DateTime.fromMillisecondsSinceEpoch((j['updated_at'] as int) * 1000),
      lastUsedAt = j['last_used_at'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch((j['last_used_at'] as int) * 1000);

  final String id;

  /// `login`, `api_token` or `o_auth`.
  final String kind;
  final String name;
  final List<String> origins;
  String get targets => origins.isEmpty ? name : origins.join(', ');
  final List<String> fields;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? lastUsedAt;
}

class SecretUsage {
  const SecretUsage(this.kind, this.name);
  final String kind;
  final String name;
}
