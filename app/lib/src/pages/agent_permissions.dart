import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../queries.dart';
import '../session.dart';
import '../settings_framework.dart';
import 'permission_editor.dart';
import 'policy_page.dart' show serviceToolKey;
import 'settings_page.dart' show SettingsUp;

class PermissionLinks extends StatelessWidget {
  const PermissionLinks({
    super.key,
    required this.session,
    required this.policy,
    required this.disabled,
    this.agentName,
    this.onProfile,
    this.onSaved,
  });
  final AppSession session;
  final String? agentName;
  final ToolPolicy? policy;
  final bool disabled;
  final ValueChanged<ToolPolicy>? onProfile, onSaved;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    // A long value beside the label would squeeze it out of a narrow row.
    final width = MediaQuery.sizeOf(context).width;
    final scaled = MediaQuery.textScalerOf(context).scale(TRTypography.labelSize) > TRTypography.labelSize;
    final stacked =
        width < 360 || (scaled && TRAdaptiveWidthClass.fromWidth(width) == TRAdaptiveWidthClass.compact);
    TRNavigationRow row(bool skills) {
      final root = skills ? 'skill:*' : '*';
      final rules = policy?.rules ?? {};
      final count = rules.keys.where((k) => k != root && k.startsWith('skill:') == skills).length;
      final value = switch (rules[root]) {
        'deny' => skills ? l.permOff : l.permDeny,
        'auto' =>
          onProfile != null
              ? l.permUnrestricted
              : skills
              ? l.permWrite
              : l.permAllow,
        'ask' => skills ? l.permRead : l.permAsk,
        _ =>
          onProfile != null
              ? l.profileInherit
              : skills
              ? l.policyUseDefault
              : l.permMode,
      };
      final exceptions = count > 0 ? Text(l.policyExceptionCount(count)) : null;
      final setting = policy == null ? LoadingRegion(child: LoadingSlot(Text(value))) : Text(value);
      return TRNavigationRow(
        label: Text(skills ? l.permSkills : l.permTools),
        description: stacked
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [setting, ?exceptions],
              )
            : exceptions,
        trailing: stacked ? null : setting,
        onPressed: () {
          if (disabled) return;
          openPermissions(
            context,
            session,
            skills,
            policy: policy,
            agentName: agentName,
            onProfile: onProfile,
            onSaved: onSaved,
          );
        },
      );
    }

    final links = TRSettingsGroup(children: [row(false), row(true)]);
    // Keep the same chevron and trailing rail while excluding all interaction.
    if (!disabled) return links;
    return LoadingRegion(child: links);
  }
}

Future<void> openPermissions(
  BuildContext context,
  AppSession session,
  bool skills, {
  ToolPolicy? policy,
  String? agentName,
  ValueChanged<ToolPolicy>? onProfile,
  ValueChanged<ToolPolicy>? onSaved,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute(
    builder: (_) => TRSurface.page(
      child: PermissionPage(
        session: session,
        skills: skills,
        policy: policy,
        agentName: agentName,
        onProfile: onProfile,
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
    this.agentName,
    this.onProfile,
    this.onSaved,
  });
  final AppSession session;
  final String? agentName;
  final bool skills;
  final ToolPolicy? policy;
  final ValueChanged<ToolPolicy>? onProfile, onSaved;
  @override
  State<PermissionPage> createState() => _PermissionPageState();
}

class _PermissionPageState extends State<PermissionPage> {
  late final queries = widget.session.queries;
  List<SkillSummary> skills = [];
  List<McpServerInfo> servers = [];
  List<PodSummary> pods = [];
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
      policy = widget.policy ?? await queries.fetch(Queries.policy);
      if (widget.skills) {
        final (list, access) = await (queries.fetch(Queries.skills), queries.fetch(Queries.skillAccess)).wait;
        skills = list;
        if (widget.onProfile == null) fallback = access == 'read_write' ? 'auto' : 'ask';
      } else {
        final (connections, library) = await (
          queries.fetch(Queries.mcpServers),
          queries.fetch(Queries.capsuleTools),
        ).wait;
        servers = connections;
        pods = library;
      }
      if (mounted) setState(() => ready = true);
    } catch (e) {
      if (mounted) setState(() => error = context.l10n.policyCouldNotLoadPermissions);
    }
  }

  Future<ToolPolicy> save(ToolPolicy next) async {
    if (widget.onProfile case final commit?) {
      commit(next);
      Navigator.pop(context);
      return next;
    }
    final session = widget.session;
    try {
      final saved = await session.api.savePolicy(next);
      queries.invalidate([Queries.policy]);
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
                        description: s.enabled ? s.description : l.permDisabled,
                      ),
                ],
              ),
            PermissionGroup('skill:project:*', l.permProjectSkills, []),
          ]
        : _tools(l, servers, pods);
    final known = {
      for (final g in groups) ...[g.key, ...g.items.map((i) => i.key)],
      '*',
      'skill:*',
    };
    final others = [
      for (final k in snapshot.rules.keys)
        if (!known.contains(k) && k.startsWith('skill:') == widget.skills) PermissionItem(k, k),
    ];
    if (others.isNotEmpty) {
      groups.add(PermissionGroup(widget.skills ? 'skill:*' : '*', l.policyPreviousExceptions, others));
    }
    return PermissionEditor(
      skills: widget.skills,
      profile: widget.onProfile != null,
      agentName: widget.agentName,
      policy: snapshot,
      loading: !ready,
      key: ValueKey(ready),
      groups: groups,
      fallback: fallback,
      save: save,
    );
  }
}

List<PermissionGroup> _tools(AppLocalizations l, List<McpServerInfo> servers, List<PodSummary> pods) {
  PermissionGroup group(
    String key,
    String label,
    Map<String, String> data, {
    Map<String, String> help = const {},
  }) => PermissionGroup(key, label, [
    for (final e in data.entries) PermissionItem(e.key, e.value, description: help[e.key]),
  ]);
  return [
    group('env_*', l.settingsEnvironments, {
      'env_exec': l.policyRunCommands,
      'env_list': l.requestListWorkspaces,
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
      'env_service:*': l.localMcp,
    }),
    for (final s in servers)
      PermissionGroup('service:${s.id}:*', s.name, [
        for (final t in s.tools)
          PermissionItem(
            serviceToolKey('service:${s.id}:', t.name),
            t.name,
            enabled: s.enabled,
            description: !s.enabled
                ? l.permServiceDisabled
                : t.readOnly
                ? l.policyReportedAsReadOnly
                : null,
          ),
      ]),
  ];
}
