import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../demo/demo_session.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../queries.dart';
import '../session.dart';
import '../settings_framework.dart';
import 'permission_editor.dart';
import 'settings_page.dart' show SettingsUp;

/// Entries into the permission editor: tools, skills and capsules, or one [service].
class PermissionLinks extends StatelessWidget {
  const PermissionLinks({
    super.key,
    required this.session,
    required this.policy,
    required this.disabled,
    this.profile = false,
    this.agentName,
    this.service,
    this.ownerDirty,
    this.onDraft,
    this.onSaved,
  });
  final AppSession session;

  /// Shows an agent's own rules.
  final bool profile;
  final String? agentName;
  final McpServerInfo? service;
  final ToolPolicy? policy;
  final bool disabled;
  final bool Function()? ownerDirty;

  /// An agent or service keeps [policy] in its own draft and saves it there.
  /// The global rules have no such page and save themselves.
  final ValueChanged<Map<String, String>>? onDraft;
  final ValueChanged<ToolPolicy>? onSaved;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    void open(PermissionScope scope) => openPermissions(
      context,
      session,
      scope,
      policy: policy,
      profile: profile,
      agentName: agentName,
      service: service,
      ownerDirty: ownerDirty,
      onDraft: onDraft,
      onSaved: onSaved,
    );
    // A long value beside the label would squeeze it out of a narrow row.
    final width = MediaQuery.sizeOf(context).width;
    final compact =
        TRAdaptiveWidthClass.fromWidth(width) == TRAdaptiveWidthClass.compact ||
        MediaQuery.textScalerOf(context).scale(TRTypography.labelSize) > TRTypography.labelSize;
    TRNavigationRow row(PermissionScope scope) {
      final skills = scope == PermissionScope.skills;
      final stacked = compact || skills;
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
          .where((k) => k != root && (prefix == null ? scope.includes(k) : k.startsWith(prefix)))
          .length;
      if (scope == PermissionScope.capsules) {
        return TRNavigationRow(
          label: Text(scope.title(l)),
          description: count > 0 ? Text(l.policyExceptionCount(count)) : null,
          onPressed: () {
            if (!disabled) open(scope);
          },
        );
      }
      final own = rules[root];
      final value = permissionLabel(l, own, skills: skills);
      final exceptions = count > 0 ? Text(l.policyExceptionCount(count)) : null;
      final Widget setting;
      if (policy == null) {
        setting = LoadingRegion(child: LoadingSlot(Text(value)));
      } else if (own != null) {
        setting = Text(value);
      } else if (!profile && !skills) {
        setting = Text(inheritedLabel(l, rules['*'] ?? policy!.mode, skills: false));
      } else {
        setting = _InheritedDefault(session: session, profile: profile, skills: skills);
      }
      return TRNavigationRow(
        label: Text(service != null ? l.settingsPolicy : scope.title(l)),
        description: stacked
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [setting, ?exceptions],
              )
            : exceptions,
        trailing: stacked ? null : setting,
        onPressed: () {
          if (!disabled) open(scope);
        },
      );
    }

    if (!disabled) {
      if (service == null && !profile) {
        session.onScenario(context, 'policy.capsules', () => open(PermissionScope.capsules));
      }
      final scene = service != null
          ? 'mcp.permissions'
          : profile
          ? 'agents.permissions'
          : 'policy.tools';
      session.onScenario(context, scene, () => open(PermissionScope.tools));
    }
    final links = TRSettingsGroup(
      children: [
        if (service != null)
          row(PermissionScope.tools)
        else
          for (final scope in PermissionScope.values) row(scope),
      ],
    );
    // Keep the same chevron and trailing rail while excluding all interaction.
    if (!disabled) return links;
    return LoadingRegion(child: links);
  }
}

/// The agent draft contains only overrides. Do not present its placeholder
/// mode as the global default while the real settings are loading.
class _InheritedDefault extends StatefulWidget {
  const _InheritedDefault({required this.session, required this.profile, required this.skills});
  final AppSession session;
  final bool profile, skills;
  @override
  State<_InheritedDefault> createState() => _InheritedDefaultState();
}

class _InheritedDefaultState extends State<_InheritedDefault> {
  late Future<String> base = _load();
  Future<String> _load() async {
    final queries = widget.session.queries;
    final skills = widget.skills;
    if (widget.profile) {
      final global = await queries.fetch(Queries.policy);
      if (!skills) return global.rules['*'] ?? global.mode;
      if (global.rules['skill:*'] case final value?) return value;
    }
    return await queries.fetch(Queries.skillAccess) == 'read_write' ? 'auto' : 'ask';
  }

  @override
  void didUpdateWidget(_InheritedDefault oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session ||
        oldWidget.profile != widget.profile ||
        oldWidget.skills != widget.skills) {
      base = _load();
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<String>(
    future: base,
    builder: (context, state) => Text(inheritedLabel(context.l10n, state.data, skills: widget.skills)),
  );
}

Future<void> openPermissions(
  BuildContext context,
  AppSession session,
  PermissionScope scope, {
  ToolPolicy? policy,
  bool profile = false,
  String? agentName,
  McpServerInfo? service,
  bool Function()? ownerDirty,
  ValueChanged<Map<String, String>>? onDraft,
  ValueChanged<ToolPolicy>? onSaved,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute(
    builder: (_) => TRSurface.page(
      child: PermissionPage(
        session: session,
        scope: scope,
        policy: policy,
        profile: profile,
        agentName: agentName,
        service: service,
        ownerDirty: ownerDirty,
        onDraft: onDraft,
        onSaved: onSaved,
      ),
    ),
  ),
);

class PermissionPage extends StatefulWidget {
  const PermissionPage({
    super.key,
    required this.session,
    this.scope = PermissionScope.tools,
    this.policy,
    this.profile = false,
    this.agentName,
    this.service,
    this.ownerDirty,
    this.onDraft,
    this.onSaved,
  }) : assert(onDraft == null ? !profile && service == null : policy != null);
  final AppSession session;

  /// Edits one agent instead of setting the global rules.
  final bool profile;
  final String? agentName;
  final McpServerInfo? service;
  final PermissionScope scope;
  bool get skills => scope == PermissionScope.skills;

  /// The draft to edit with [onDraft]. Otherwise shown until the latest saved
  /// rules arrive.
  final ToolPolicy? policy;
  final bool Function()? ownerDirty;
  final ValueChanged<Map<String, String>>? onDraft;
  final ValueChanged<ToolPolicy>? onSaved;
  @override
  State<PermissionPage> createState() => _PermissionPageState();
}

class _PermissionPageState extends State<PermissionPage> {
  late final queries = widget.session.queries;
  List<SkillSummary> skills = [];
  List<McpServerInfo> servers = [];
  List<CapsuleSummary> capsuleCards = [];
  List<PolicyTool> catalog = [];
  Map<String, String> globalRules = {};
  Map<String, String> globalSkills = {};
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
      final profile = widget.profile;
      // Start from the latest saved rules unless the page below holds a draft.
      policy = widget.onDraft != null ? widget.policy! : await queries.fetch(Queries.policy);
      final global = profile ? await queries.fetch(Queries.policy) : policy;
      if (profile) globalRules = global.rules;
      fallback = global.mode;
      if (widget.scope == PermissionScope.capsules) {
        // The tool catalog omits view-only capsules. Read the whole library.
        final installed = <String, CapsuleSummary>{};
        String? cursor;
        do {
          final page = await queries.readCapsules('', cursor);
          if (!mounted) return;
          for (final card in page.items) {
            installed[card.id] = card;
          }
          cursor = page.nextCursor;
        } while (cursor != null);
        capsuleCards = installed.values.toList();
      } else if (widget.skills) {
        final (list, access) = await (queries.fetch(Queries.skills), queries.fetch(Queries.skillAccess)).wait;
        skills = list;
        final base = access == 'read_write' ? 'auto' : 'ask';
        fallback = base;
        if (profile) {
          final rules = globalRules;
          globalSkills = {
            for (final s in list)
              s.id:
                  rules['skill:${s.id}'] ??
                  rules[s.source == 'system' ? 'skill:system:*' : 'skill:user:*'] ??
                  rules['skill:*'] ??
                  base,
          };
        }
      } else {
        final (tools, connections, library) = await (
          queries.fetch(Queries.policyTools),
          queries.fetch(Queries.mcpServers),
          queries.fetch(Queries.capsuleTools),
        ).wait;
        catalog = tools;
        servers = connections;
        capsuleCards = library;
      }
      if (mounted) setState(() => ready = true);
    } catch (e) {
      if (mounted) setState(() => error = context.l10n.policyCouldNotLoadPermissions);
    }
  }

  Future<ToolPolicy> save(ToolPolicy next) async {
    final session = widget.session;
    try {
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
        heading: SettingsHeading.secondary(widget.scope.title(l), readingColumn: true),
        leading: const SettingsUp(),
        error: error,
        retry: load,
        children: const [],
      );
    }
    final snapshot = ready ? policy : widget.policy ?? ToolPolicy(mode: 'auto', rules: {});
    final groups = widget.scope == PermissionScope.capsules
        ? _capsules(l, capsuleCards, globalRules)
        : widget.skills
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
                        global: globalSkills[s.id],
                        description: s.enabled ? s.description : l.permDisabled,
                      ),
                ],
              ),
            PermissionGroup('skill:project:*', l.permProjectSkills, []),
          ]
        : _tools(l, catalog, servers, capsuleCards, widget.service, loading: !ready);
    final profile = widget.profile;
    final service = widget.service == null ? null : 'service:${widget.service!.id}:';
    final known = {
      for (final g in groups) ...[
        g.key,
        for (final i in g.items) ...[
          i.key,
          // Shown on the tool itself, or inert once it is no longer read-only.
          if (i.key.startsWith('service:') || (profile && i.reads)) 'read:${i.key}',
        ],
      ],
      '*',
      'skill:*',
    };
    final others = [
      for (final k in snapshot.rules.keys)
        if (!known.contains(k) &&
            (service == null ? widget.scope.includes(k) : permissionKey(k).startsWith(service)))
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
      scope: widget.scope,
      profile: profile,
      service: service == null ? null : '$service*',
      agentName: widget.agentName,
      policy: snapshot,
      loading: !ready,
      groups: groups,
      fallback: fallback,
      globalRules: globalRules,
      save: widget.onDraft == null ? save : null,
      onDraft: widget.onDraft,
    );
  }
}

List<PermissionGroup> _capsules(
  AppLocalizations l,
  List<CapsuleSummary> installed,
  Map<String, String> global,
) {
  final actions = {
    'read': l.factAccessRead,
    'create': l.environmentsCreate,
    'edit': l.commonEdit,
    'delete': l.commonDelete,
    'run': l.reviewDoRun,
  };
  List<PermissionItem> items([String? id]) => [
    for (final MapEntry(key: action, value: label) in actions.entries)
      if (id == null || action != 'create')
        PermissionItem(
          id == null ? 'capsule:$action' : 'capsule:$action:$id',
          label,
          description: action == 'run' ? l.capsuleRunHint : null,
          global:
              (id == null ? null : global['capsule:$action:$id']) ?? global['capsule:$action'] ?? global['*'],
        ),
  ];
  return [
    PermissionGroup('defaults', l.capsulePermissionDefaults, items()),
    for (final card in installed) PermissionGroup('installed:${card.id}', card.title, items(card.id)),
  ];
}

/// Groups the server's catalog for display. Labels and help here only decorate
/// it: tools and groups without a translation appear under their own key.
List<PermissionGroup> _tools(
  AppLocalizations l,
  List<PolicyTool> catalog,
  List<McpServerInfo> servers,
  List<CapsuleSummary> capsuleCards,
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
  // Management now lives under Capsules. Existing raw overrides are still
  // editable as previous exceptions, not a second set of action controls.
  final remaining = <String, List<PolicyTool>>{};
  for (final tool in catalog) {
    if (tool.group == 'capsule_*') continue;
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
          advertised: names[t.key] == null
              ? null
              : 'mcp__${s.name}__${names[t.key]!.replaceAll(RegExp(r'[^a-zA-Z0-9_-]', unicode: true), '_')}',
          reads: t.readOnly,
          global: t.global,
          description: [
            // Off only hides the tool from the agent; its rule stays editable.
            if (only == null && !s.enabled) l.permServiceDisabled,
            if (t.readOnly) l.policyReportedAsReadOnly,
            if (t.description.isNotEmpty) t.description,
          ].join(' · '),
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
          reads:
              t.readOnly &&
              (t.key.startsWith('service:') ||
                  const {
                    'device_list',
                    'time_now',
                    'env_list',
                    'skill_read',
                    'skill_list',
                    'skill_tree',
                  }.contains(t.key)),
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
        'browser_wait': l.activityWaitForThePage,
        'browser_blockers': l.browserBlockers,
        'browser_resolve': l.browserResolve,
        'browser_click': l.activitySelectAnItemOnThePage,
        'browser_dialog': l.permBrowserDialog,
        'browser_select': l.activityChooseAnOptionOnThePage,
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
        'browser_dialog': l.permBrowserDialogHelp,
        'browser_blockers': l.browserBlockersHelp,
        'browser_resolve': l.browserResolveHelp,
        'browser_wait': l.browserWaitHelp,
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
      'agent_read': l.activityReadAgents,
      'instructions_write': l.activityEditInstructions,
    }),
    group('chats_*', l.searchChats, {
      'chats_search': l.activitySearchChats,
      'chats_read': l.activityReadChat,
    }),
    group('goal_*', l.chatGoal, {
      'goal_get': l.goalReadLabel,
      'goal_create': l.environmentsCreate,
      'goal_update': '${l.goalCompleted} / ${l.goalBlocked}',
      'goal_control': '${l.permPause} / ${l.permResume} / ${l.commonEdit} / ${l.goalClear}',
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
    group('capsule__*', l.permCapsuleTools, {
      for (final card in capsuleCards)
        for (final t in card.tools) 'capsule__${card.id}__$t': '${card.title} · $t',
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
