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
  if (tool == 'browser_dialog') {
    final answer = a['action'] == 'accept' || a['action'] == 'dismiss';
    return _ApprovalDecision(
      label,
      l.settingsBrowser,
      target: _approvalHost(a['origin']),
      question: switch (a['action']) {
        'accept' => l.browserDialogAskAccept,
        'dismiss' => l.browserDialogAskDismiss,
        _ => null,
      },
      description: answer ? l.browserDialogRisk : null,
      button: l.requestAllowOnce,
    );
  }
  if (_approvalHost(a['origin']) case final String origin when tool.startsWith('browser_')) {
    final profile = _approvalTarget(a['profile']);
    final site = tool == 'browser_open' && a['scope'] == 'task';
    final navigation = tool == 'browser_open' && a['navigation'] == true;
    final link = tool == 'browser_fill_secret';
    return _ApprovalDecision(
      site
          ? l.browserSiteLabel
          : navigation
          ? l.permBrowserActionUrl
          : link
          ? l.browserLinkLabel
          : label,
      l.settingsBrowser,
      target: [origin, ?profile].join(' · '),
      question: switch (tool) {
        'browser_open' when site && navigation => l.browserApproveSiteAndAddress,
        'browser_open' when site => l.browserApproveSite,
        'browser_open' => l.browserApproveAddress,
        'browser_fill_secret' => l.browserApproveLogin,
        'browser_screenshot' => l.browserApproveModel,
        'browser_upload' => l.browserApproveUpload,
        'browser_download' => l.browserApproveDownload,
        'browser_popup' => l.browserApprovePopup,
        _ => l.browserApproveAction,
      },
      description: switch (tool) {
        'browser_open' when navigation => null,
        'browser_open' when site => l.browserSiteScope,
        'browser_open' => l.permBrowserActionUrlHelp,
        'browser_fill_secret' => l.browserLinkScope,
        'browser_download' when a['authenticated'] == true => l.browserDownloadRisk,
        'browser_screenshot' || 'browser_upload' || 'browser_popup' || 'browser_download' => null,
        _ => l.browserActionRisk,
      },
      button: l.requestAllowOnce,
    );
  }
  switch (tool) {
    case 'shell':
    case 'env_exec':
      return _ApprovalDecision(
        l.requestRunCommand,
        l.factCommand,
        target: env,
        description: l.approvalShellAccess,
      );
    case 'time_now':
      return _ApprovalDecision(l.promptVariable('time_now'), l.reviewTool);
    case 'env_list':
      return _ApprovalDecision(l.requestListWorkspaces, l.settingsEnvironments, target: env);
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
    case 'file_write':
      return _ApprovalDecision(
        l.activityCreateTextFile,
        l.filesSharedFiles,
        question: l.approvalAskCreateTextFile,
        description: l.approvalCreateTextFile,
      );
    case 'file_edit':
      return _ApprovalDecision(
        l.activityEditFileCopy,
        l.filesSharedFiles,
        question: l.approvalAskEditFileCopy,
        description: l.approvalEditFileCopy,
      );
    case 'file_preview':
      return _ApprovalDecision(
        l.activityPreviewFile,
        l.filesSharedFiles,
        question: a['javascript'] == true ? l.approvalAskRunFile : l.approvalAskPreviewFile,
        description: a['javascript'] == true ? l.approvalRunFile : l.approvalPreviewFile,
      );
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
    case 'browser_resolve':
    case 'browser_select':
    case 'browser_type':
    case 'browser_press':
      return _ApprovalDecision(
        switch (tool) {
          'browser_click' => l.requestClickOnThePage,
          'browser_resolve' => l.browserResolve,
          'browser_select' => l.activityChooseAnOptionOnThePage,
          'browser_press' => l.requestSendAKeystroke,
          _ => a['submit'] == true ? l.approvalTypeSubmit : l.requestEnterTextOnThePage,
        },
        l.settingsBrowser,
        description: l.requestThisMaySubmitInformationOrChangeSomething,
      );
    case 'browser_open':
    case 'browser_back':
    case 'browser_snapshot':
    case 'browser_blockers':
    case 'browser_wait':
    case 'browser_screenshot':
    case 'browser_scroll':
    case 'browser_close':
    case 'browser_request_help':
    case 'browser_fill_secret':
    case 'browser_enter_code':
      return _ApprovalDecision(label, l.settingsBrowser, target: tool == 'browser_open' ? host : null);
    case 'net':
      return _ApprovalDecision(l.approvalRequestNetwork, l.sourceNetwork, description: l.approvalExternal);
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
    case 'agent_read':
      return _ApprovalDecision(label, l.profileAgents, target: _approvalTarget(a['agent']));
    case 'instructions_read':
    case 'instructions_write':
      final scope = tool == 'instructions_write' ? a['scope'] : null;
      return _ApprovalDecision(
        label,
        l.customInstructions,
        target: switch (scope) {
          'global' => l.instructionsGlobal,
          'agent' => _approvalTarget(a['agent']),
          _ => null,
        },
        description: switch (scope) {
          'global' => l.approvalInstructionsGlobal,
          'agent' => l.approvalInstructionsOwn,
          _ => null,
        },
      );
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

// The origin is already in the header. Keep page-supplied text separate
// from policy copy, and pass unrecognized arguments through normal review.
Widget? _browserFacts(AppLocalizations l, String tool, Map args) {
  final data = Map.of(args);
  if (data['origin'] == _approvalHost(data['origin'])) data.remove('origin');
  if (data['scope'] == 'once' || (tool == 'browser_open' && data['scope'] == 'task')) {
    data.remove('scope');
  }
  if (tool == 'browser_open' && data['navigation'] is bool) data.remove('navigation');
  const navigation = 'One navigation · may send data or make a payment';
  const download = ' · signed-in browser → Files (agent readable)';
  if (tool == 'browser_open' && args['scope'] == 'once' && data['control'] == navigation) {
    data.remove('control');
  }
  if (tool == 'browser_download' && data['authenticated'] == true) {
    data.remove('authenticated'); // Explicitly stated in the risk description.
    if (data['control'] case final String text when text.endsWith(download)) {
      data['control'] = text.substring(0, text.length - download.length);
    }
  }
  final lines = <Widget>[];
  void line(String label, Object value) => lines.add(AppText.selectableDetail('$label: $value'));

  if (tool == 'browser_dialog') {
    if (data['action'] == 'accept' || data['action'] == 'dismiss') data.remove('action');
    final kind = switch (data['kind']) {
      'alert' => l.browserDialogAlert,
      'confirm' => l.browserDialogConfirm,
      'prompt' => l.browserDialogPrompt,
      'beforeunload' => l.browserDialogLeaveTitle,
      _ => null,
    };
    if (kind != null) {
      data.remove('kind');
      line(l.browserDialogType, kind);
    }
  }
  if (args['scope'] != 'task' &&
      const {
        'browser_open',
        'browser_click',
        'browser_select',
        'browser_resolve',
        'browser_blockers',
        'browser_wait',
        'browser_back',
        'browser_press',
        'browser_type',
      }.contains(tool)) {
    line(l.scheduleAction, describeAction(tool, args, messages: l).label);
  }
  if (tool == 'browser_wait' && data['clear'] == true) data.remove('clear');
  if (tool == 'browser_resolve') {
    for (final key in ['message', 'button', 'control']) {
      if (data[key] case final String text) {
        data.remove(key);
        line(switch (key) {
          'message' => l.blockerMessage,
          'button' => l.blockerButton,
          _ => l.blockerControl,
        }, quotedSiteText(text));
      }
    }
  }
  for (final (key, label) in [
    ('profile', l.browserProfileLabel),
    ('tab', l.browserTabLabel),
    ('source', l.factSource),
    ('source_tab', l.browserSourceTab),
    ('login', l.browserLoginLabel),
    ('file', l.factFile),
    ('size', l.browserFileBytes),
    ('control', l.browserControlLabel),
    ('destination', l.factDestination),
    ('key', l.browserKeyLabel),
    ('submit', l.browserSubmitLabel),
    ('ref', l.factElement),
    ('model', l.browserShareModel),
    ('authenticated', l.browserAuthenticated),
    ('id', l.factId),
  ]) {
    final value = data[key];
    if (value is Map || value is List) continue;
    data.remove(key);
    if (value == null || (key == 'control' && value == '')) continue;
    line(label, switch (value) {
      true => l.factYes,
      false => l.factNo,
      final String text => _approvalTarget(text) ?? l.factValueEmpty,
      _ => value,
    });
  }
  if (data.isNotEmpty) lines.add(ActionFacts(tool: tool, arguments: data));
  return lines.isEmpty ? null : TRFlowColumn.related(children: lines);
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
    // Shell and browser confirmations accept only a single decision, even
    // if a historical client advertises an obsolete repeat flag.
    final shell = tool == 'env_exec' || tool == 'shell';
    final browser = tool.startsWith('browser_') && args is Map && _approvalHost(args['origin']) != null;
    final subject = request.subject;
    final origin = switch ((tool, args)) {
      ('net' || 'fetch', {'origin': final String origin}) => origin,
      _ => null,
    };
    final always = request.rememberTool && subject != null;
    final scoped = !shell && !browser && (request.rememberChat || request.rememberService || always);
    // Consent to run files covers this chat, so repeated fixes stay unattended.
    final chatFirst = tool == 'file_preview' && scoped && request.rememberChat;
    final owner = switch (subject) {
      ApprovalSubject(agentName: final String name) => l.approvalForAgent(name),
      ApprovalSubject(:final id) => l.approvalForCapsule(id),
      null => null,
    };
    final description = [
      if ((!scoped || decision.route != null) && owner != null) owner,
      if (decision.description case final text? when text.isNotEmpty && !(scoped && origin != null)) text,
      if (scoped && origin != null) l.approvalOriginScope(origin),
      if (scoped && always && subject.agentName == null) l.approvalCapsuleStanding,
      if (chatFirst) l.approvalRunFileChat else if (scoped && origin == null) l.approvalRepeat,
    ];
    final facts = ActionFacts(tool: tool, arguments: args);
    return TRChatRequestCard(
      icon: describeAction(tool, args, messages: l).icon,
      intent: AppAction.request(destructive: decision.danger, sensitive: true),
      eyebrow: scoped && owner != null && decision.route == null
          ? owner
          : browser
          ? _approvalHost(args['origin'])
          : decision.route != null ||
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
          ? scoped && owner != null
                ? '$owner · ${decision.resolved}'
                : decision.resolved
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
      body: !pending || (scoped && args is Map && args.isEmpty && decision.route == null)
          ? null
          : scoped && origin != null && args is Map && args['operation'] is String
          ? AppText.selectableDetail('${args['operation']} · $origin')
          : browser
          ? _browserFacts(l, tool, args)
          : tool == 'file_preview'
          // Identifiers, sizes and selectors are for review, not the decision.
          ? TRDisclosureButton(
              key: ValueKey('$id-details'),
              label: Text(l.requestRequestDetails),
              content: facts,
            )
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
          appearance: AppAction.cancel,
          onPressed: () => responder.deny(id),
          child: Text(l.requestDeny),
        ),
      ],
      actions: [
        if (scoped)
          TRMenu.split(
            intent: AppAction.approval(destructive: decision.danger),
            primaryAction: () =>
                chatFirst ? responder.approve(id, scope: ApprovalScope.chat) : responder.approve(id),
            trigger: Text(chatFirst ? l.requestAllowInThisChat : l.requestAllowOnce),
            label: l.requestMoreApprovalOptions,
            menuChildren: [
              if (chatFirst)
                TRMenuItem(onPressed: () => responder.approve(id), child: Text(l.requestAllowOnce))
              else if (request.rememberChat)
                TRMenuItem(
                  leadingIcon: const Icon(LucideIcons.messageSquare),
                  onPressed: () => responder.approve(id, scope: ApprovalScope.chat),
                  child: Text(origin == null ? l.requestAllowThisActionInThisChat : l.requestAllowInThisChat),
                ),
              if (always)
                TRMenuItem(
                  leadingIcon: const Icon(LucideIcons.shieldCheck),
                  onPressed: () => responder.approve(id, scope: ApprovalScope.tool),
                  child: Text(origin == null ? l.approvalAlwaysTool : l.approvalAlwaysOrigin),
                ),
              if (request.rememberService)
                TRMenuItem(
                  leadingIcon: const Icon(LucideIcons.shieldCheck),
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
