import '../core_client.dart';

const _builtIn = {
  'env_*': ['env_exec', 'env_list', 'env_service:*'],
  'file_*': [
    'file_list',
    'file_search',
    'file_read',
    'file_write',
    'file_edit',
    'file_preview',
    'file_send',
    'file_copy',
  ],
  'browser_*': [
    'browser_open',
    'browser_tabs',
    'browser_snapshot',
    'browser_wait',
    'browser_click',
    'browser_select',
    'browser_dialog',
    'browser_type',
    'browser_press',
    'browser_fill_secret',
    'browser_enter_code',
    'browser_request_help',
    'browser_scroll',
    'browser_back',
    'browser_popup',
    'browser_upload',
    'browser_download',
    'browser_screenshot',
    'browser_share',
    'browser_site',
    'browser_action_url',
    'browser_link',
    'browser_close',
  ],
  'device_*': ['device_list', 'device_location'],
  'subagent_*': ['subagent_run', 'subagent_spawn', 'subagent_list', 'subagent_wait', 'subagent_cancel'],
  'skill_*': [
    'skill_list',
    'skill_read',
    'skill_tree',
    'skill_write',
    'skill_edit',
    'skill_move',
    'skill_delete',
  ],
  'notes_*': ['notes_search', 'notes_read', 'notes_write'],
  'instructions_*': ['agent_read', 'instructions_write'],
  'chats_*': ['chats_search', 'chats_read'],
  'goal_*': ['goal_get', 'goal_create', 'goal_update', 'goal_control'],
  'schedule_*': [
    'schedule_list',
    'schedule_get',
    'schedule_history',
    'schedule_create',
    'schedule_update',
    'schedule_pause',
    'schedule_resume',
    'schedule_run',
    'schedule_delete',
  ],
  'capsule_*': [
    'capsule_list',
    'capsule_create',
    'capsule_info',
    'capsule_read',
    'capsule_write',
    'capsule_edit',
    'capsule_delete_file',
    'capsule_save',
    'capsule_validate',
    'capsule_preview',
    'capsule_capture',
  ],
  '*': ['runtime_run', 'dry_run', 'fetch', 'time_now', 'ask_user', 'request_credential', 'mcp_add'],
};

final _reads = RegExp(r'_(list|read|search|get|tree|history|info|tabs|now)$');

/// A synthetic permission catalog with the server's shape. Its decisions only
/// approximate the server: rules first, then the approval mode.
List<Map<String, dynamic>> demoPolicyTools(
  ToolPolicy policy, {
  Iterable<McpServerInfo> servers = const [],
  Iterable<PodSummary> capsules = const [],
}) {
  Map<String, dynamic> tool(String key, String group, {String description = '', bool readOnly = false}) {
    final rules = policy.rules;
    final inherited = rules[extendedPermissions[key]] ?? rules[group] ?? rules['*'];
    final remembered = readOnly && inherited != 'deny' && rules['read:$key'] == 'auto' ? 'auto' : null;
    return {
      'key': key,
      'group': group,
      'description': description,
      'read_only': readOnly,
      // The catalog describes answers, not just status checks. A click
      // block still wins even over an explicit dialog allow.
      'global': key == 'browser_dialog'
          ? (inherited == 'deny' || rules[key] == 'deny' ? 'deny' : 'ask')
          : rules[key] ??
                remembered ??
                inherited ??
                (policy.mode == 'auto' || readOnly || _reads.hasMatch(key) ? 'auto' : 'ask'),
    };
  }

  return [
    for (final MapEntry(key: group, value: keys) in _builtIn.entries)
      for (final key in keys)
        tool(key, group, description: key == 'browser_tabs' ? 'List open browser tabs.' : ''),
    for (final capsule in capsules)
      for (final name in capsule.tools) tool('capsule__${capsule.id}__$name', 'capsule__*'),
    for (final server in servers)
      for (final t in server.tools)
        tool(
          serviceToolKey('service:${server.id}:', t.name),
          'service:${server.id}:*',
          description: t.description,
          readOnly: t.readOnly,
        ),
  ];
}
