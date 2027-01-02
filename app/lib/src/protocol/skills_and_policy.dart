part of '../core_client.dart';

/// Mirrors `proto::skills`.
class SkillSummary {
  SkillSummary.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      name = j['name'] as String,
      description = j['description'] as String,
      enabled = j['enabled'] as bool,
      source = j['source'] as String,
      revision = j['revision'] as String?,
      files = [
        for (final f in j['files'] as List) f is String ? f : (f as Map<String, dynamic>)['path'] as String,
      ],
      updatedAt = DateTime.fromMillisecondsSinceEpoch((j['updated_at'] as int) * 1000);

  final String id;
  final String name;
  final String description;
  final bool enabled;

  /// `user`, `agent` or immutable `system`.
  final String source;
  final List<String> files;
  final String? revision;
  final DateTime updatedAt;
}

class SkillFileData {
  SkillFileData({required this.path, required this.content});
  SkillFileData.fromJson(Map<String, dynamic> j)
    : path = j['path'] as String,
      content = j['content'] as String;
  String path;
  String content;
  Map<String, Object?> toJson() => {'path': path, 'content': content};
}

class SkillDetail {
  SkillDetail.fromJson(Map<String, dynamic> j)
    : summary = SkillSummary.fromJson(j),
      metadata = j['metadata'] as String? ?? '',
      body = j['body'] as String,
      directories = List<String>.from(j['directories'] as List? ?? const []),
      files = [for (final f in j['files'] as List) SkillFileData.fromJson(f as Map<String, dynamic>)];

  final SkillSummary summary;
  final String metadata;
  final String body;
  final List<SkillFileData> files;
  final List<String> directories;
}

/// Mirrors `proto::mcp::McpServer`.
class McpServerInfo {
  McpServerInfo.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      name = j['name'] as String,
      title = j['title'] as String,
      url = j['url'] as String,
      auth = j['auth'] as String,
      enabled = j['enabled'] as bool,
      source = j['source'] as String,
      status = j['status'] as String,
      connection = j['connection'] as String? ?? j['status'] as String,
      tools = [for (final t in j['tools'] as List) McpToolInfo.fromJson(t as Map<String, dynamic>)],
      lastError = j['last_error'] as String?;

  final String id;
  final String name;
  final String title;
  final String url;

  /// `none`, `token` or `oauth`.
  final String auth;
  final bool enabled;
  final String source;

  /// `connected`, `needs_auth`, `error` or `disabled`.
  final String status;

  /// The last connection result, also for a service that is off.
  final String connection;
  final List<McpToolInfo> tools;
  final String? lastError;
}

class McpToolInfo {
  McpToolInfo.fromJson(Map<String, dynamic> j)
    : name = j['name'] as String,
      description = j['description'] as String? ?? '',
      readOnly = j['read_only'] as bool? ?? false;
  final String name;
  final String description;
  final bool readOnly;
}

class ToolPolicy {
  ToolPolicy({required this.rules, required this.mode, this.revision = 0});
  ToolPolicy.fromJson(Map<String, dynamic> j)
    : rules = Map<String, String>.from(j['rules'] as Map),
      mode = j['mode'] as String,
      revision = j['revision'] as int;
  final Map<String, String> rules;
  final String mode;
  final int revision;
  ToolPolicy change({String? mode, Map<String, String>? rules}) =>
      ToolPolicy(mode: mode ?? this.mode, rules: rules ?? this.rules, revision: revision);
  Map<String, Object?> toJson() => {'rules': rules, 'mode': mode, 'revision': revision};
}

/// Tools that follow another tool's exact rule until they have their own, as on
/// the server.
const extendedPermissions = {
  'agent_read': 'instructions_read',
  'browser_dialog': 'browser_click',
  'browser_blockers': 'browser_snapshot',
  'browser_resolve': 'browser_click',
  'browser_select': 'browser_click',
  'browser_wait': 'browser_snapshot',
};

/// Preview the same layer as the editor, excluding the exact rule being edited.
/// Only an absent result falls through to the global catalog decision.
String? inheritedToolRule(Map<String, String> rules, String key, {String? advertised}) {
  String? pattern(String name) {
    String? best;
    for (final k in rules.keys) {
      if (k == key || k.length <= (best?.length ?? 1) || !k.endsWith('*')) continue;
      if (name.startsWith(k.substring(0, k.length - 1))) best = k;
    }
    return rules[best];
  }

  final base = extendedPermissions[key];
  if (base != null &&
      !rules.keys.any((k) {
        if (!k.endsWith('*')) return false;
        final prefix = k.substring(0, k.length - 1);
        return key.startsWith(prefix) && !base.startsWith(prefix);
      })) {
    return rules[base] ?? pattern(base) ?? rules['*'];
  }
  final specific = pattern(key);
  if (specific != null) return specific;
  if (advertised != null) {
    // Legacy agent profiles used the bare service key or advertised tool name.
    return rules[key.substring(0, key.lastIndexOf(':'))] ??
        rules[advertised] ??
        pattern(advertised) ??
        rules['*'];
  }
  return key == 'tool_search' || key == 'tool_execute' ? null : rules['*'];
}

/// One entry of the server's permission catalog. [key] is the exact rule key,
/// [group] its wildcard and [global] the decision of the saved global policy.
class PolicyTool {
  PolicyTool.fromJson(Map<String, dynamic> j)
    : key = j['key'] as String,
      group = j['group'] as String,
      description = j['description'] as String? ?? '',
      readOnly = j['read_only'] as bool? ?? false,
      global = j['global'] as String;
  final String key, group, description, global;
  final bool readOnly;
}

/// The rule key of one service tool; [prefix] is `service:<id>:`.
String serviceToolKey(String prefix, String name) =>
    '$prefix${utf8.encode(name).map((v) => v.toRadixString(16).padLeft(2, '0')).join()}';

enum ApprovalScope { once, chat, service, tool, capsule }
