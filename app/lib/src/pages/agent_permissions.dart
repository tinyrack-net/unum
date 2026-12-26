import 'package:flutter/foundation.dart' show mapEquals;
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../demo/demo_session.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../queries.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import 'permission_editor.dart';
import 'settings_page.dart' show SettingsUp;

/// Entries into the permission editor: tools and skills, or one [service].
class PermissionLinks extends StatelessWidget {
  const PermissionLinks({
    super.key,
    required this.session,
    required this.policy,
    required this.disabled,
    this.profile = false,
    this.agent,
    this.service,
    this.ownerDirty,
    this.onAgents,
    this.onSaved,
  }) : assert(agent == null || profile);
  final AppSession session;

  /// Shows an agent's own rules. Without a saved [agent] there is nothing to
  /// save to, so the rows only explain when they become available.
  final bool profile;
  final AgentProfile? agent;
  final McpServerInfo? service;
  final ToolPolicy? policy;
  final bool disabled;
  final bool Function()? ownerDirty;
  final ValueChanged<AgentProfiles>? onAgents;
  final ValueChanged<ToolPolicy>? onSaved;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    void open(bool skills) => openPermissions(
      context,
      session,
      skills,
      policy: policy,
      agent: agent,
      service: service,
      ownerDirty: ownerDirty,
      onAgents: onAgents,
      onSaved: onSaved,
    );
    final unsaved = profile && agent == null && !disabled;
    // A long value beside the label would squeeze it out of a narrow row.
    final width = MediaQuery.sizeOf(context).width;
    final scaled = MediaQuery.textScalerOf(context).scale(TRTypography.labelSize) > TRTypography.labelSize;
    final stacked =
        width < 360 || (scaled && TRAdaptiveWidthClass.fromWidth(width) == TRAdaptiveWidthClass.compact);
    TRNavigationRow row(bool skills) {
      final service = this.service;
      final prefix = service == null ? null : 'service:${service.id}:';
      final root = prefix != null
          ? '$prefix*'
          : skills
          ? 'skill:*'
          : '*';
      final rules = policy?.rules ?? {};
      final count = rules.keys
          .map(permissionKey)
          .toSet()
          .where(
            (k) => k != root && (prefix == null ? k.startsWith('skill:') == skills : k.startsWith(prefix)),
          )
          .length;
      final value = switch (rules[root]) {
        'deny' => skills ? l.permOff : l.permDeny,
        'auto' =>
          profile
              ? l.permUnrestricted
              : skills
              ? l.permWrite
              : l.permAllow,
        'ask' => skills ? l.permRead : l.permAsk,
        _ =>
          profile
              ? l.profileInherit
              : skills || service != null
              ? l.policyUseDefault
              : l.permMode,
      };
      final exceptions = count > 0 ? Text(l.policyExceptionCount(count)) : null;
      final setting = policy == null ? LoadingRegion(child: LoadingSlot(Text(value))) : Text(value);
      return TRNavigationRow(
        label: Text(
          service != null
              ? l.settingsPolicy
              : skills
              ? l.permSkills
              : l.permTools,
        ),
        description: stacked
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [setting, ?exceptions],
              )
            : exceptions,
        trailing: stacked ? null : setting,
        onPressed: unsaved
            ? null
            : () {
                if (!disabled) open(skills);
              },
      );
    }

    if (!disabled && !unsaved) {
      final scene = service != null
          ? 'mcp.permissions'
          : profile
          ? 'agents.permissions'
          : 'policy.tools';
      session.onScenario(context, scene, () => open(false));
    }
    final links = TRSettingsGroup(children: [row(false), if (service == null) row(true)]);
    // Keep the same chevron and trailing rail while excluding all interaction.
    if (unsaved) return TRFlowColumn.related(children: [links, AppText.support(l.permAfterCreate)]);
    if (!disabled) return links;
    return LoadingRegion(child: links);
  }
}

Future<void> openPermissions(
  BuildContext context,
  AppSession session,
  bool skills, {
  ToolPolicy? policy,
  AgentProfile? agent,
  McpServerInfo? service,
  bool Function()? ownerDirty,
  ValueChanged<AgentProfiles>? onAgents,
  ValueChanged<ToolPolicy>? onSaved,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute(
    builder: (_) => TRSurface.page(
      child: PermissionPage(
        session: session,
        skills: skills,
        policy: policy,
        agent: agent,
        service: service,
        ownerDirty: ownerDirty,
        onAgents: onAgents,
        onSaved: onSaved,
      ),
    ),
  ),
);

class PermissionPage extends StatefulWidget {
  const PermissionPage({
    super.key,
    required this.session,
    required this.skills,
    this.policy,
    this.agent,
    this.service,
    this.ownerDirty,
    this.onAgents,
    this.onSaved,
  });
  final AppSession session;

  /// The saved profile to restrict. Its rules are reread before editing.
  final AgentProfile? agent;
  final McpServerInfo? service;
  final bool skills;

  /// Shown until the latest saved rules arrive.
  final ToolPolicy? policy;
  final bool Function()? ownerDirty;
  final ValueChanged<AgentProfiles>? onAgents;
  final ValueChanged<ToolPolicy>? onSaved;
  @override
  State<PermissionPage> createState() => _PermissionPageState();
}

class _PermissionPageState extends State<PermissionPage> {
  late final queries = widget.session.queries;
  List<SkillSummary> skills = [];
  List<McpServerInfo> servers = [];
  List<PodSummary> pods = [];
  List<PolicyTool> catalog = [];
  Map<String, String> skillLimits = {};
  String fallback = 'inherit';
  late ToolPolicy policy;
  bool ready = false;
  String? error;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    if (error != null) setState(() => error = null);
    try {
      final profile = widget.agent != null;
      // Start from the latest saved rules, not from a copy the page below kept.
      policy = profile ? _rulesOf(await queries.fetch(Queries.agents)) : await queries.fetch(Queries.policy);
      if (widget.skills) {
        final (list, access) = await (queries.fetch(Queries.skills), queries.fetch(Queries.skillAccess)).wait;
        skills = list;
        final base = access == 'read_write' ? 'auto' : 'ask';
        if (profile) {
          final rules = (await queries.fetch(Queries.policy)).rules;
          skillLimits = {
            for (final s in list)
              s.id:
                  rules['skill:${s.id}'] ??
                  rules[s.source == 'system' ? 'skill:system:*' : 'skill:user:*'] ??
                  rules['skill:*'] ??
                  base,
          };
        } else {
          fallback = base;
        }
      } else {
        final (tools, connections, library) = await (
          queries.fetch(Queries.policyTools),
          queries.fetch(Queries.mcpServers),
          queries.fetch(Queries.capsuleTools),
        ).wait;
        catalog = tools;
        servers = connections;
        pods = library;
      }
      if (mounted) setState(() => ready = true);
    } catch (e) {
      if (mounted) setState(() => error = context.l10n.policyCouldNotLoadPermissions);
    }
  }

  AgentProfile? _saved(AgentProfiles data) => data.agents.where((a) => a.id == widget.agent!.id).firstOrNull;

  ToolPolicy _rulesOf(AgentProfiles data) {
    final agent = _saved(data);
    if (agent == null) throw ApiException(404, context.l10n.profileMissing);
    return ToolPolicy(mode: 'auto', rules: agent.permissions, revision: data.revision);
  }

  /// Replaces only this agent's rules in the latest document. Rules someone
  /// else changed since this page read them are a conflict, not a merge.
  Future<ToolPolicy> _saveAgent(ToolPolicy next) async {
    var data = await queries.fresh(Queries.agents);
    if (!mounted) return next;
    final current = _rulesOf(data).rules;
    // A lost response may have hidden an earlier success of the same save.
    if (!mapEquals(current, next.rules)) {
      if (!mapEquals(current, policy.rules)) throw ApiException(409, context.l10n.draftConflict);
      data = await queries.saveAgents(
        AgentProfiles(
          revision: data.revision,
          defaultId: data.defaultId,
          agents: [
            for (final a in data.agents) a.id == widget.agent!.id ? a.withPermissions({...next.rules}) : a,
          ],
        ),
      );
    }
    if (!mounted) return next;
    policy = _rulesOf(data);
    widget.onAgents?.call(data);
    return policy;
  }

  Future<ToolPolicy> save(ToolPolicy next) async {
    final session = widget.session;
    try {
      if (widget.agent != null) return await _saveAgent(next);
      final saved = await session.api.savePolicy(next);
      queries.invalidate([Queries.policy, Queries.policyTools]);
      if (mounted) {
        policy = saved;
        widget.onSaved?.call(saved);
      }
      return saved;
    } on ApiException catch (e) {
      if (e.unauthorized) await session.unauthorized();
      rethrow;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    if (!ready && error != null) {
      return SettingsPage(
        pattern: const Preferences(),
        heading: SettingsHeading.secondary(widget.skills ? l.permSkills : l.permTools, readingColumn: true),
        leading: const SettingsUp(),
        error: error,
        retry: load,
        children: const [],
      );
    }
    final snapshot = ready ? policy : widget.policy ?? ToolPolicy(mode: 'auto', rules: {});
    final groups = widget.skills
        ? [
            for (final system in [false, true])
              PermissionGroup(
                system ? 'skill:system:*' : 'skill:user:*',
                system ? l.permSystemSkills : l.permUserSkills,
                [
                  for (final s in skills)
                    if ((s.source == 'system') == system)
                      PermissionItem(
                        'skill:${s.id}',
                        s.name,
                        readOnly: system,
                        enabled: s.enabled,
                        global: skillLimits[s.id],
                        description: s.enabled ? s.description : l.permDisabled,
                      ),
                ],
              ),
            PermissionGroup('skill:project:*', l.permProjectSkills, []),
          ]
        : _tools(l, catalog, servers, pods, widget.service, loading: !ready);
    final profile = widget.agent != null;
    final service = widget.service == null ? null : 'service:${widget.service!.id}:';
    final known = {
      for (final g in groups) ...[
        g.key,
        for (final i in g.items) ...[
          i.key,
          // Shown on the tool itself, or inert once it is no longer read-only.
          if (!profile && i.key.startsWith('service:')) 'read:${i.key}',
        ],
      ],
      '*',
      'skill:*',
    };
    final others = [
      for (final k in snapshot.rules.keys)
        if (!known.contains(k) &&
            (service == null
                ? k.startsWith('skill:') == widget.skills
                : permissionKey(k).startsWith(service)))
          PermissionItem(k, k, pattern: k.endsWith('*')),
    ];
    if (others.isNotEmpty) {
      final root = service != null
          ? '$service*'
          : widget.skills
          ? 'skill:*'
          : '*';
      groups.add(PermissionGroup(root, l.policyPreviousExceptions, others));
    }
    return PermissionEditor(
      session: widget.session,
      draft: profile
          ? SettingsDraft.instructions
          : service != null
          ? SettingsDraft.mcp
          : SettingsDraft.permissions,
      ownerDirty: widget.ownerDirty,
      skills: widget.skills,
      profile: profile,
      service: service == null ? null : '$service*',
      agentName: widget.agent?.name,
      policy: snapshot,
      loading: !ready,
      groups: groups,
      fallback: fallback,
      save: save,
    );
  }
}

/// Groups the server's catalog for display. Labels and help here only decorate
/// it: tools and groups without a translation appear under their own key.
List<PermissionGroup> _tools(
  AppLocalizations l,
  List<PolicyTool> catalog,
  List<McpServerInfo> servers,
  List<PodSummary> pods,
  McpServerInfo? only, {
  bool loading = false,
}) {
  if (only != null && loading) {
    // The rows are known before their rules, so they keep their place.
    final prefix = 'service:${only.id}:';
    return [
      PermissionGroup('$prefix*', only.title, [
        for (final t in only.tools) PermissionItem(serviceToolKey(prefix, t.name), t.name),
      ]),
    ];
  }
  final remaining = <String, List<PolicyTool>>{};
  for (final tool in catalog) {
    (remaining[tool.group] ??= []).add(tool);
  }
  PermissionGroup service(McpServerInfo s, String label) {
    final prefix = 'service:${s.id}:';
    final names = {for (final t in s.tools) serviceToolKey(prefix, t.name): t.name};
    return PermissionGroup('$prefix*', label, [
      for (final t in remaining.remove('$prefix*') ?? const <PolicyTool>[])
        PermissionItem(
          t.key,
          names[t.key] ?? t.key,
          enabled: s.enabled,
          reads: t.readOnly,
          global: t.global,
          description: s.enabled
              ? [
                  if (t.readOnly) l.policyReportedAsReadOnly,
                  if (t.description.isNotEmpty) t.description,
                ].join(' · ')
              : l.permServiceDisabled,
        ),
    ]);
  }

  if (only != null) {
    return [service(servers.where((s) => s.id == only.id).firstOrNull ?? only, only.title)];
  }
  PermissionGroup group(
    String key,
    String label,
    Map<String, String> labels, {
    Map<String, String> help = const {},
  }) {
    final tools = {for (final t in remaining.remove(key) ?? const <PolicyTool>[]) t.key: t};
    return PermissionGroup(key, label, [
      for (final t in [for (final k in labels.keys) ?tools.remove(k), ...tools.values])
        PermissionItem(
          t.key,
          labels[t.key] ?? t.key,
          reads: t.readOnly && t.key.startsWith('service:'),
          global: t.global,
          description:
              help[t.key] ?? (labels.containsKey(t.key) || t.description.isEmpty ? null : t.description),
        ),
    ]);
  }

  final groups = [
    group('env_*', l.settingsEnvironments, {
      'env_exec': l.policyRunCommands,
      'env_list': l.requestListWorkspaces,
      'env_service:*': l.localMcp,
    }),
    group('file_*', l.settingsFiles, {
      'file_list': l.activityFindSharedFiles,
      'file_search': l.approvalSearchFiles,
      'file_read': l.activityReadASharedFile,
      'file_write': l.activityCreateTextFile,
      'file_edit': l.activityEditFileCopy,
      'file_preview': l.activityPreviewFile,
      'file_send': l.activitySaveASharedFile,
      'file_copy': l.filesCopy,
    }),
    group(
      'browser_*',
      l.settingsBrowser,
      {
        'browser_open': l.activityOpenAWebsite,
        'browser_snapshot': l.activityReadThePage,
        'browser_click': l.activitySelectAnItemOnThePage,
        'browser_type': l.activityEnterInformationOnThePage,
        'browser_press': l.activityPressAKey,
        'browser_fill_secret': l.activitySignInToTheWebsite,
        'browser_enter_code': l.activityEnterAVerificationCode,
        'browser_request_help': l.activityAskForHelpInTheBrowser,
        'browser_scroll': l.activityScrollThroughThePage,
        'browser_back': l.activityReturnToThePreviousPage,
        'browser_popup': l.browserPopupLabel,
        'browser_upload': l.permBrowserUpload,
        'browser_download': l.permBrowserDownload,
        'browser_screenshot': l.activityCaptureThePage,
        'browser_share': l.permBrowserShare,
        'browser_site': l.browserSiteLabel,
        'browser_action_url': l.permBrowserActionUrl,
        'browser_link': l.browserLinkLabel,
        'browser_close': l.activityCloseTheBrowser,
      },
      help: {
        'browser_site': l.permBrowserSiteHelp,
        'browser_action_url': l.permBrowserActionUrlHelp,
        'browser_link': l.permBrowserLinkHelp,
      },
    ),
    group('device_*', l.settingsDevices, {
      'device_list': l.approvalDevices,
      'device_location': l.activityCheckYourLocation,
    }),
    group('subagent_*', l.subagentTitle, {
      'subagent_run': l.profileRun,
      'subagent_spawn': l.profileSpawn,
      'subagent_list': l.permListAgents,
      'subagent_wait': l.permWait,
      'subagent_cancel': l.commonCancel,
    }),
    group('skill_*', l.settingsSkills, {
      'skill_list': l.approvalListSkills,
      'skill_read': l.requestReadSkill,
      'skill_tree': l.approvalSkillTree,
      'skill_write': l.policyCreateOrUpdateSkills,
      'skill_edit': l.policyEditSkillText,
      'skill_move': l.policyMoveSkillFile,
      'skill_delete': l.policyDeleteSkills,
    }),
    group('notes_*', l.notesTitle, {
      'notes_search': l.activitySearchNotes,
      'notes_read': l.policyNotesRead,
      'notes_write': l.policyNotesWrite,
    }),
    group('instructions_*', l.customInstructions, {
      'instructions_read': l.activityReadInstructions,
      'instructions_write': l.activityEditInstructions,
    }),
    group('chats_*', l.searchChats, {
      'chats_search': l.activitySearchChats,
      'chats_read': l.activityReadChat,
    }),
    group('goal_*', l.chatGoal, {
      'goal_get': l.permRead,
      'goal_create': l.environmentsCreate,
      'goal_update': l.commonEdit,
      'goal_control': '${l.permPause} / ${l.permResume} / ${l.goalClear}',
    }),
    group('schedule_*', l.schedulesTitle, {
      'schedule_list': l.activityCheckSchedules,
      'schedule_get': l.approvalReadTask,
      'schedule_history': l.approvalReadHistory,
      'schedule_create': l.activitySchedule,
      'schedule_update': l.commonEdit,
      'schedule_pause': l.permPause,
      'schedule_resume': l.permResume,
      'schedule_run': l.schedulesRun,
      'schedule_delete': l.commonDelete,
    }),
    group('capsule_*', l.settingsCapsules, {
      'capsule_list': l.activityInstalledCapsules,
      'capsule_create': l.environmentsCreate,
      'capsule_info': l.chatView,
      'capsule_read': l.requestReadFile,
      'capsule_write': l.policyCreateOrReplaceFiles,
      'capsule_edit': l.activityEditCapsule,
      'capsule_delete_file': l.skillsRemoveFile,
      'capsule_save': l.activitySaveCapsule,
      'capsule_validate': l.activityTestCapsule,
      'capsule_preview': l.permPreview,
      'capsule_capture': l.activityCaptureThePage,
    }),
    group('capsule__*', l.permCapsuleTools, {
      for (final pod in pods)
        for (final t in pod.tools) 'capsule__${pod.id}__$t': '${pod.title} · $t',
    }),
    group('*', l.permOtherTools, {
      'runtime_run': l.activityRunCode,
      'dry_run': l.activityTestCode,
      'fetch': l.activityContactAWebsite,
      'time_now': l.permTime,
      'ask_user': l.permQuestion,
      'request_credential': l.permCredential,
      'mcp_add': l.policyAddAService,
    }),
    for (final s in servers) service(s, s.name),
  ];
  return [...groups, for (final key in remaining.keys.toList()) group(key, key, const {})];
}
