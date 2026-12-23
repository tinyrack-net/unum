part of 'request_card.dart';

// Only use known target fields. In particular, an MCP argument named `env`
// need not identify the machine running the tool, and `action` is not policy.
String? _approvalTarget(Object? value) {
  if (value is! String || value.trim().isEmpty) return null;
  return value.replaceAll(RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]'), ' ').trim();
}

String? _approvalHost(Object? value) {
  if (value is! String) return null;
  final uri = Uri.tryParse(value);
  if (uri == null || !{'http', 'https'}.contains(uri.scheme) || uri.host.isEmpty) return null;
  return uri.origin;
}

class _ApprovalDecision {
  const _ApprovalDecision(
    this.title,
    this.context, {
    this.target,
    this.question,
    this.route,
    this.serviceLabel,
    this.description,
    this.button,
    this.danger = false,
  });
  final String title, context;
  final String? target, description, button, question, route, serviceLabel;
  final bool danger;

  String get resolved => target == null ? title : '$title · $target';
}

_ApprovalDecision _approvalDecision(AppLocalizations l, ApprovalRequest request) {
  final tool = request.tool;
  final a = switch (request.arguments) {
    final Map args => args,
    _ => const {},
  };
  late final env = _approvalTarget(a['env']);
  late final name = _approvalTarget(a['name']);
  late final path = _approvalTarget(a['path']);
  late final host = _approvalHost(a['url']);
  late final task = a['task'] is Map ? a['task'] as Map : const {};
  late final taskName = _approvalTarget(task['name']);
  late final file = _approvalTarget(a['file']);
  late final label = describeAction(tool, a, messages: l).label;
  switch (tool) {
    case 'shell':
    case 'env_exec':
      return _ApprovalDecision(
        l.requestRunCommand,
        l.factCommand,
        target: env,
        description: l.approvalShellAccess,
      );
    case 'env_list':
    case 'env_status':
      return _ApprovalDecision(
        tool == 'env_list' ? l.requestListWorkspaces : l.requestCheckWorkspaceStatus,
        l.settingsEnvironments,
        target: env,
      );
    case 'read':
    case 'write':
    case 'env_read_file':
    case 'env_write_file':
    case 'env_list_dir':
    case 'file_copy':
      final write = const {'write', 'env_write_file', 'file_copy'}.contains(tool);
      return _ApprovalDecision(
        switch (tool) {
          'env_read_file' || 'read' => l.requestReadFile,
          'env_write_file' || 'write' => l.requestWriteFile,
          'env_list_dir' => l.requestListFiles,
          _ => l.filesCopy,
        },
        l.settingsFiles,
        target: path == null ? env : [?env, path].join(' · '),
        description: write ? l.requestAnExistingFileAtThisPathWill : null,
        button: tool == 'file_copy' ? l.commonCopy : null,
      );
    case 'file_list':
    case 'file_search':
      return _ApprovalDecision(
        tool == 'file_search' ? l.approvalSearchFiles : l.requestListFiles,
        l.filesSharedFiles,
        description: a['conversation_id'] == 'current' ? null : l.approvalFilesAcrossChats,
      );
    case 'file_read':
      return _ApprovalDecision(l.requestReadFile, l.filesSharedFiles, description: l.approvalFileInput);
    case 'file_send':
      final single = switch (a['files']) {
        [final Map item] => item,
        null => a,
        _ => const {},
      };
      return _ApprovalDecision(
        l.approvalSendFiles,
        l.settingsFiles,
        target: _approvalTarget(single['name']) ?? _approvalTarget(single['env']),
        button: l.requestSend,
      );
    case 'schedule_create':
    case 'schedule_update':
    case 'schedule_resume':
      final update = tool == 'schedule_update';
      final resume = tool == 'schedule_resume';
      return _ApprovalDecision(
        update
            ? l.scheduleUpdate
            : resume
            ? l.scheduleResume
            : l.scheduleApproval,
        l.schedulesTitle,
        target: taskName,
        description: [
          if (update) l.scheduleRestart,
          if (task['action'] case {'type': 'reminder'})
            l.scheduleNotificationHint
          else
            l.approvalScheduledAccess,
          if (task['action'] case {'type': 'capsule'} when !resume) l.scheduleApprove,
        ].join(' '),
        button: update
            ? l.commonSave
            : resume
            ? l.commonResume
            : l.scheduleTitle,
      );
    case 'schedule_run':
      return _ApprovalDecision(
        l.scheduleRunNow,
        l.schedulesTitle,
        target: taskName,
        description: l.approvalRunExtra,
        button: l.schedulesRun,
      );
    case 'schedule_pause':
      return _ApprovalDecision(l.schedulePause, l.schedulesTitle, target: taskName, button: l.commonPause);
    case 'schedule_delete':
      return _ApprovalDecision(
        l.scheduleDelete,
        l.schedulesTitle,
        target: taskName,
        description: l.scheduleDeleteHint,
        button: l.commonDelete,
        danger: true,
      );
    case 'schedule_list':
    case 'schedule_get':
    case 'schedule_history':
      return _ApprovalDecision(
        switch (tool) {
          'schedule_history' => l.approvalReadHistory,
          'schedule_get' => l.approvalReadTask,
          _ => l.scheduleRead,
        },
        l.schedulesTitle,
        target: taskName,
      );
    case 'skill_list':
    case 'skill_tree':
    case 'skill_read':
    case 'skill_write':
    case 'skill_edit':
    case 'skill_move':
    case 'skill_delete':
      final remove = tool == 'skill_delete';
      return _ApprovalDecision(
        switch (tool) {
          'skill_list' => l.approvalListSkills,
          'skill_tree' => l.approvalSkillTree,
          'skill_read' => l.requestReadSkill,
          'skill_edit' => l.skillsEditTitle,
          'skill_move' => l.approvalMoveFile,
          'skill_delete' => file == null ? l.requestDeleteSkill : l.approvalDeleteFile,
          _ => l.requestSaveSkill,
        },
        l.settingsSkills,
        target: name,
        description: remove && file == null ? l.skillsTheSkillAndItsFilesAreDeleted : null,
        button: switch (tool) {
          'skill_write' || 'skill_edit' => l.commonSave,
          'skill_delete' => l.commonDelete,
          _ => null,
        },
        danger: remove,
      );
    case 'browser_click':
    case 'browser_type':
    case 'browser_press':
      return _ApprovalDecision(
        switch (tool) {
          'browser_click' => l.requestClickOnThePage,
          'browser_press' => l.requestSendAKeystroke,
          _ => a['submit'] == true ? l.approvalTypeSubmit : l.requestEnterTextOnThePage,
        },
        l.settingsBrowser,
        description: l.requestThisMaySubmitInformationOrChangeSomething,
      );
    case 'browser_open':
    case 'browser_back':
    case 'browser_snapshot':
    case 'browser_screenshot':
    case 'browser_scroll':
    case 'browser_close':
    case 'browser_request_help':
    case 'browser_fill_secret':
    case 'browser_enter_code':
      return _ApprovalDecision(label, l.settingsBrowser, target: tool == 'browser_open' ? host : null);
    case 'fetch':
      final method = a.containsKey('method') ? a['method'] : 'GET';
      final valid = const {'GET', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE'}.contains(method);
      final authenticated = a['credential'] != null;
      return _ApprovalDecision(
        valid && host != null
            ? (authenticated ? l.approvalSendAuthenticated : l.approvalSend)(method.toString(), host)
            : l.approvalRequestNetwork,
        l.sourceNetwork,
        description: [
          if (!valid || host == null) l.approvalExternal,
          if (a['save_to'] != null) l.approvalResponseFile,
        ].join(' '),
        danger: method == 'DELETE',
        button: l.requestSend,
      );
    case 'runtime_run':
    case 'dry_run':
      final script = a['script'] is Map ? a['script'] as Map : a;
      return _ApprovalDecision(
        tool == 'dry_run' ? l.activityTestCode : l.activityRunCode,
        'JavaScript',
        description: tool == 'dry_run'
            ? l.approvalSimulated
            : script['fetch'] is List && (script['fetch'] as List).isNotEmpty
            ? l.approvalRuntimeNetwork
            : null,
      );
    case 'mcp_add':
      return _ApprovalDecision(
        l.activityConnectAService,
        l.settingsMcp,
        target: host,
        description: l.mcpSharedScope,
        button: l.requestConnect,
      );
    case 'device_list':
    case 'device_location':
      return _ApprovalDecision(
        tool == 'device_list' ? l.approvalDevices : label,
        l.commonDevice,
        target: _approvalTarget(a['device']),
      );
    case 'chats_search':
    case 'chats_read':
      return _ApprovalDecision(label, l.searchChats);
    case 'notes_search':
    case 'notes_read':
    case 'notes_write':
      return _ApprovalDecision(
        label,
        l.notesTitle,
        target: tool == 'notes_write' ? _approvalTarget(a['title']) : null,
      );
    case 'instructions_read':
    case 'instructions_write':
      return _ApprovalDecision(label, l.customInstructions);
  }
  final local = tool.startsWith('envmcp__');
  if (!local && !tool.startsWith('mcp__')) {
    return _ApprovalDecision(
      l.approvalOther,
      l.reviewTool,
      description: '${l.scheduleAction}: $tool\n${l.approvalExternal}',
    );
  }
  // The route identifies the call. Neither its wording nor provider metadata
  // establishes intent, safety or the scope of a grant.
  final parts = tool.split('__').skip(1).toList();
  final readable = parts.length == (local ? 3 : 2) && parts.every((part) => part.trim().isNotEmpty);
  final action = readable ? _approvalTarget(parts.last.replaceAll('_', ' ')) : null;
  final service = action == null ? null : _approvalTarget(parts.take(parts.length - 1).join(' · '));
  final target = service == null ? null : '$service · $action';
  final advertised = _approvalTarget(request.action);
  return _ApprovalDecision(
    l.activityUseAConnectedService,
    service ?? l.settingsMcp,
    target: target,
    question: action == null
        ? l.approvalAskService
        : l.approvalAskServiceAction(switch (parts.last) {
            'send_message' => l.serviceMessageAction,
            'list_files' => l.serviceListFilesAction,
            _ => action,
          }),
    route: tool,
    serviceLabel:
        advertised != tool &&
            advertised?.replaceAll('_', ' ').toLowerCase() != target?.replaceAll('_', ' ').toLowerCase()
        ? advertised
        : null,
    description: [
      if (request.summary == 'This service describes the action as read-only.') l.approvalReadOnly,
      l.approvalExternal,
    ].join(' '),
  );
}

class _ApprovalCard extends StatelessWidget {
  const _ApprovalCard({
    required this.id,
    required this.request,
    required this.state,
    required this.responder,
  });
  final String id;
  final ApprovalRequest request;
  final RequestState state;
  final RequestResponder responder;

  @override
  Widget build(BuildContext context) {
    final args = request.arguments;
    final tool = request.tool;
    if (args is Map &&
        (_capsuleActions.contains(tool) ||
            ((tool == 'runtime_run' || tool == 'dry_run') && args['capsule'] is String))) {
      return _capsuleCard(context, args);
    }
    final l = context.l10n;
    final pending = state is RequestPending;
    final decision = _approvalDecision(l, request);
    // Shell approvals are strictly one-shot, including historical clients
    // which may advertise an obsolete repeat flag.
    final shell = tool == 'env_exec' || tool == 'shell';
    final scoped = !shell && (request.rememberChat || request.rememberService);
    final description = [
      if (decision.description case final text? when text.isNotEmpty) text,
      if (scoped) l.approvalRepeat,
    ];
    final facts = ActionFacts(tool: tool, arguments: args);
    return TRChatRequestCard(
      icon: describeAction(tool, args, messages: l).icon,
      intent: AppAction.request(destructive: decision.danger, sensitive: true),
      eyebrow:
          decision.route != null ||
              const {
                'env_read_file',
                'env_write_file',
                'env_list_dir',
                'read',
                'write',
                'file_copy',
              }.contains(tool)
          ? decision.context
          : decision.target ?? decision.context,
      title: !pending
          ? decision.resolved
          : decision.question ??
                switch (tool) {
                  'env_read_file' || 'read' || 'file_read' => l.approvalAskRead,
                  'env_exec' || 'shell' => l.approvalAskShell,
                  'schedule_create' => l.approvalAskSchedule,
                  'schedule_update' => l.approvalAskScheduleUpdate,
                  'schedule_delete' => l.approvalAskScheduleDelete,
                  'schedule_resume' => l.approvalAskScheduleResume,
                  'schedule_pause' => l.approvalAskSchedulePause,
                  'schedule_run' => l.approvalAskScheduleRun,
                  'env_write_file' || 'write' => l.approvalAskWrite,
                  'runtime_run' => l.approvalAskRunCode,
                  'dry_run' => l.approvalAskTestCode,
                  _ => '${decision.title}?',
                },
      description: description.isEmpty ? null : description.join('\n'),
      resolvedLabel: pending ? null : _resolved(l, state, approvals: true),
      resolvedIcon: state is RequestApproved ? LucideIcons.check : LucideIcons.ban,
      body: !pending
          ? null
          : decision.route == null
          ? facts
          : TRFlowColumn.group(
              children: [
                if (args is! Map || args.isNotEmpty) facts,
                TRDisclosureButton(
                  key: ValueKey(id),
                  label: Text(l.approvalToolId),
                  content: TRFlowColumn.related(
                    children: [
                      AppText.selectableDetail(decision.route!),
                      if (decision.serviceLabel case final label?)
                        AppText.selectableDetail('${l.approvalServiceLabel}: $label'),
                    ],
                  ),
                ),
              ],
            ),
      secondaryActions: [
        TRButton(
          appearance: AppAction.alternative,
          onPressed: () => responder.deny(id),
          child: Text(l.requestDeny),
        ),
      ],
      actions: [
        if (scoped)
          TRMenu.split(
            intent: AppAction.approval(destructive: decision.danger),
            primaryAction: () => responder.approve(id),
            trigger: Text(l.requestAllowOnce),
            label: l.requestMoreApprovalOptions,
            menuChildren: [
              if (request.rememberChat)
                TRMenuItem(
                  onPressed: () => responder.approve(id, scope: ApprovalScope.chat),
                  child: Text(l.requestAllowThisActionInThisChat),
                ),
              if (request.rememberService)
                TRMenuItem(
                  onPressed: () => responder.approve(id, scope: ApprovalScope.service),
                  child: Text(l.requestAlwaysAllowThisReadOnThisService),
                ),
            ],
          )
        else
          TRButton(
            intent: AppAction.approval(destructive: decision.danger),
            onPressed: () => responder.approve(id),
            child: Text(shell ? l.requestExecuteOnce : decision.button ?? l.requestAllow),
          ),
      ],
    );
  }
}
