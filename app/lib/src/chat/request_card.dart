import 'package:unum_app/src/l10n/localization.dart';

import 'dart:convert';
import 'dart:typed_data';

import 'package:pinenacl/x25519.dart' as nacl;

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import 'activity.dart' show describeAction;
import '../mcp_connect.dart';

import 'package:url_launcher/url_launcher.dart';

import 'browser_viewer.dart';
import 'chat_markdown.dart';

/// Answers to a request, sent on the chat socket.
abstract interface class RequestResponder {
  /// For actions that call the REST API first (connecting an MCP server).
  CoreApi get api;
  void approve(String request, {ApprovalScope scope = ApprovalScope.once});
  void connected(String request);
  void connectionFailed(String request);
  void submitForm(String request, Map<String, Object?> values);
  void linkDone(String request);
  void deny(String request);
  void choose(String request, int option);
  void answer(String request, List<QuestionAnswer> answers);
  void dismiss(String request);
  void verify(String request, List<int> sealedCode);
  void submitCredential(String request, Map<String, String> fields);
}

/// A request from the agent in the transcript: pending, it asks; resolved,
/// it collapses to one line. Cards hold only the form: the agent explains in
/// the chat what it needs and why.
class RequestCard extends StatelessWidget {
  const RequestCard({
    required this.id,
    required this.request,
    required this.state,
    required this.responder,
    super.key,
  });

  final String id;
  final AgentRequest request;
  final RequestState state;
  final RequestResponder responder;

  @override
  Widget build(BuildContext context) {
    final pending = state is RequestPending;
    return switch (request) {
      final ApprovalRequest r => _ApprovalCard(id: id, request: r, state: state, responder: responder),
      final ChoiceRequest r => _QuestionsCard(
        key: ValueKey(id),
        id: id,
        questions: [Question(question: r.question, options: r.options)],
        legacy: true,
        state: state,
        responder: responder,
        resolvedLabel: switch (state) {
          RequestPending() => null,
          RequestChosen(:final option) when option >= 0 && option < r.options.length => r.options[option],
          _ => _resolved(context.l10n, state),
        },
      ),
      final QuestionsRequest r => _QuestionsCard(
        key: ValueKey(id),
        id: id,
        questions: r.questions,
        state: state,
        responder: responder,
        resolvedLabel: pending ? null : _repliedLabel(context.l10n, r.questions, state),
      ),
      final AccountChoiceRequest r => TRChatRequestCard(
        icon: LucideIcons.userRound,
        eyebrow: _host(r.origin),
        title: context.l10n.requestAccountTitle,
        resolvedLabel: pending
            ? null
            : switch (state) {
                RequestChosen(:final option) when option >= 0 && option < r.accounts.length =>
                  r.accounts[option],
                _ => _resolved(context.l10n, state),
              },
        body: TRChatRequestOptions(
          options: r.accounts,
          selected: const {},
          onSelect: (i) => responder.choose(id, i),
        ),
        secondaryActions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => responder.dismiss(id),
            child: Text(context.l10n.requestNotNow),
          ),
        ],
      ),
      final BrowserHelpRequest r => TRChatRequestCard(
        icon: LucideIcons.globe,
        eyebrow: _host(r.origin),
        title: context.l10n.requestHelp(_host(r.origin)),
        description: context.l10n.requestHelpPrivate,
        resolvedLabel: pending
            ? null
            : state is RequestAnswered
            ? context.l10n.requestControlReturned
            : context.l10n.chatCancelled,
        secondaryActions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => responder.dismiss(id),
            child: Text(context.l10n.commonCancel),
          ),
        ],
        actions: [
          TRButton(
            intent: TRIntent.primary,
            onPressed: () => showTRViewer<void>(
              context: context,
              builder: (_) => BrowserViewer(request: r, id: id, api: responder.api),
            ),
            child: Text(context.l10n.requestOpenBrowser),
          ),
        ],
      ),
      final VerificationRequest r => _VerificationCard(
        key: ValueKey(id),
        id: id,
        request: r,
        state: state,
        responder: responder,
      ),
      final CredentialRequest r => _CredentialCard(
        key: ValueKey(id),
        id: id,
        request: r,
        state: state,
        responder: responder,
      ),
      final McpConnectRequest r => _McpConnectCard(id: id, request: r, state: state, responder: responder),
      final McpFormRequest r => _McpFormCard(id: id, request: r, state: state, responder: responder),
      final McpLinkRequest r => TRChatRequestCard(
        icon: LucideIcons.externalLink,
        eyebrow: Uri.tryParse(r.url)?.host ?? r.url,
        title: context.l10n.requestOpenPageTitle(r.server.toString()),
        description: r.message,
        resolvedLabel: pending ? null : _resolved(context.l10n, state),
        secondaryActions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => responder.dismiss(id),
            child: Text(context.l10n.requestDecline),
          ),
        ],
        actions: [
          TRButton(
            appearance: TRAppearance.outline,
            leading: const Icon(LucideIcons.externalLink),
            onPressed: () => launchUrl(Uri.parse(r.url), webOnlyWindowName: '_blank'),
            child: Text(context.l10n.requestOpenPage),
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: () => responder.linkDone(id),
            child: Text(context.l10n.requestIMDone),
          ),
        ],
      ),
      UnknownRequest(:final kind) => TRChatRequestCard(
        icon: LucideIcons.circleHelp,
        title: context.l10n.requestUnsupported(kind.toString()),
        resolvedLabel: pending ? null : _resolved(context.l10n, state),
        secondaryActions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => responder.dismiss(id),
            child: Text(context.l10n.requestDismiss),
          ),
        ],
      ),
    };
  }
}

/// Present the impact before the controls. Unknown or extra arguments must
/// remain inspectable, including those beyond the transcript preview limit.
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
    final pending = state is RequestPending;
    final env = args is Map && args['env'] is String ? args['env'] as String : null;
    final schedule = request.tool.startsWith('schedule_');
    final title =
        (schedule
            ? switch (request.tool) {
                'schedule_create' => context.l10n.scheduleApproval,
                'schedule_update' => context.l10n.scheduleUpdate,
                'schedule_run' => context.l10n.scheduleRunNow,
                'schedule_pause' => context.l10n.schedulePause,
                'schedule_resume' => context.l10n.scheduleResume,
                'schedule_delete' => context.l10n.scheduleDelete,
                _ => context.l10n.scheduleRead,
              }
            : null) ??
        request.action ??
        switch (request.tool) {
          'env_exec' => context.l10n.requestRunCommand,
          'env_write_file' => context.l10n.requestWriteFile,
          'skill_write' || 'skill_edit' || 'skill_move' => context.l10n.requestSaveSkill,
          'skill_delete' => context.l10n.requestDeleteSkill,

          'skill_read' || 'skill_tree' || 'skill_list' => context.l10n.requestReadSkill,
          'mcp_add' => context.l10n.activityConnectAService,
          'browser_click' => context.l10n.requestClickOnThePage,
          'browser_type' => context.l10n.requestEnterTextOnThePage,
          'browser_press' => context.l10n.requestSendAKeystroke,
          'browser_fill_secret' => context.l10n.activitySignInToTheWebsite,
          'env_read_file' => context.l10n.requestReadFile,
          'env_list_dir' => context.l10n.requestListFiles,
          'env_list' => context.l10n.requestListWorkspaces,
          'env_status' => context.l10n.requestCheckWorkspaceStatus,
          'capsule_preview' ||
          'capsule_capture' ||
          'capsule_save' ||
          'capsule_list' ||
          'capsule_create' ||
          'capsule_read' ||
          'capsule_info' ||
          'capsule_validate' ||
          'capsule_write' ||
          'capsule_edit' ||
          'capsule_delete_file' ||
          'dry_run' ||
          'runtime_run' ||
          'file_list' ||
          'file_read' ||
          'file_copy' ||
          'file_send' ||
          'fetch' ||
          'device_location' ||
          'browser_request_help' ||
          'browser_enter_code' ||
          'browser_open' ||
          'browser_back' ||
          'browser_snapshot' ||
          'browser_screenshot' ||
          'browser_scroll' ||
          'browser_close' => describeAction(request.tool, args, messages: context.l10n).label,
          _ => request.tool.replaceAll('_', ' '),
        };
    final target = env == null
        ? title
        : context.l10n.requestActionInEnvironment((title).toString(), (env).toString());
    final destructive = request.tool == 'skill_delete' || request.tool == 'schedule_delete';
    Widget? body;
    if (pending) {
      // Show the literal shell input, including newlines. With cwd, stdin or
      // other options, keep the complete structured request instead.
      final simpleCommand =
          request.tool == 'env_exec' &&
          args is Map &&
          env != null &&
          args.length == 2 &&
          args['cmd'] is String;
      final code = simpleCommand ? args['cmd'] as String : const JsonEncoder.withIndent('  ').convert(args);
      final preview = ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: TRMeasurements.measureLg),
        child: SingleChildScrollView(
          child: TRCodeBlock(
            code: code,
            wrap: true,
            footer: Align(
              alignment: AlignmentDirectional.centerEnd,
              child: CopyIconButton(text: code),
            ),
          ),
        ),
      );
      body = preview;
    }
    return TRChatRequestCard(
      icon: schedule ? LucideIcons.calendarClock : LucideIcons.shieldQuestionMark,
      intent: destructive ? TRIntent.danger : TRIntent.warning,
      // The environment, or the raw tool for actions without one, so a
      // translated title never hides what actually runs.
      eyebrow: env ?? request.tool,
      title: pending ? '$title?' : target,
      description: switch (request.tool) {
        'env_write_file' => context.l10n.requestAnExistingFileAtThisPathWill,
        'env_exec' when env != null => null,
        'skill_delete' when args is Map && args['file'] is String => context.l10n.skillsRemoveFile,
        'skill_delete' => context.l10n.requestThisRemovesASavedSkill,
        'browser_click' ||
        'browser_press' ||
        'browser_type' => context.l10n.requestThisMaySubmitInformationOrChangeSomething,
        'capsule_capture' => [
          if (args case {'capture_device': final String name} when name.isNotEmpty)
            context.l10n.approvalCaptureDevice(name),
          context.l10n.approvalCapsuleCapture,
        ].join(' '),
        'capsule_save' => context.l10n.approvalCapsuleSave,
        'capsule_create' ||
        'capsule_write' ||
        'capsule_edit' ||
        'capsule_delete_file' => context.l10n.approvalCapsuleEdit,
        'runtime_run' when args is Map && args['script'] is Map => [
          context.l10n.approvalRuntime(
            jsonEncode(args['script']['read']),
            jsonEncode(args['script']['write']),
            jsonEncode(args['script']['fetch']),
          ),
          if (args['script']['calls'] case List calls when calls.isNotEmpty)
            '${context.l10n.capsuleTools}: ${calls.join(', ')}',
        ].join(' '),
        'fetch' when args is Map && args['url'] is String =>
          (args['credential'] is String ? context.l10n.approvalSendAuthenticated : context.l10n.approvalSend)(
            args['method']?.toString() ?? 'GET',
            args['url'] as String,
          ),
        'file_read' ||
        'file_copy' ||
        'file_send' ||
        'file_list' ||
        'capsule_list' ||
        'dry_run' => context.l10n.approvalAccess,
        _ =>
          request.action == null
              ? null
              : switch (request.summary) {
                  'This service describes the action as read-only.' => context.l10n.approvalReadOnly,
                  'This may change data or send information outside Unum. Review the details before allowing it.' =>
                    context.l10n.approvalExternal,
                  _ => request.summary,
                },
      },
      resolvedLabel: pending ? null : _resolved(context.l10n, state, approvals: true),
      resolvedIcon: state is RequestApproved ? LucideIcons.check : LucideIcons.ban,
      body: body,
      secondaryActions: [
        TRButton(
          appearance: TRAppearance.ghost,
          onPressed: () => responder.deny(id),
          child: Text(context.l10n.requestDeny),
        ),
      ],
      actions: [
        TRButton(
          intent: destructive ? TRIntent.danger : TRIntent.primary,
          onPressed: () => responder.approve(
            id,
            scope: request.tool == 'capsule_save' ? ApprovalScope.capsule : ApprovalScope.once,
          ),
          child: Text(
            request.tool == 'schedule_create'
                ? context.l10n.scheduleTitle
                : request.rememberChat || request.rememberService
                ? context.l10n.requestAllowOnce
                : context.l10n.requestAllow,
          ),
        ),
        if (request.rememberChat || request.rememberService)
          TRMenu.icon(
            icon: const Icon(LucideIcons.chevronDown),
            label: context.l10n.requestMoreApprovalOptions,
            menuChildren: [
              if (request.rememberChat)
                TRMenuItem(
                  onPressed: () => responder.approve(id, scope: ApprovalScope.chat),
                  child: Text(context.l10n.requestAllowThisActionInThisChat),
                ),
              if (request.rememberService)
                TRMenuItem(
                  onPressed: () => responder.approve(id, scope: ApprovalScope.service),
                  child: Text(context.l10n.requestAlwaysAllowThisReadOnThisService),
                ),
            ],
          ),
      ],
    );
  }
}

/// The host of an origin, for the one line naming where a form goes.
String _host(String origin) {
  final uri = Uri.tryParse(origin);
  if (uri == null || uri.host.isEmpty || uri.scheme != 'https') return origin;
  return uri.authority;
}

String _resolved(AppLocalizations l, RequestState state, {bool approvals = false}) => switch (state) {
  RequestApproved() => l.requestAllowed,
  RequestDenied() => l.requestDenied,
  RequestChosen() || RequestReplied() => l.requestAnswered,
  RequestStored() => l.requestSavedToTheVault,
  RequestConnected() => l.requestConnected,
  RequestConnectionFailed() => l.authConnectionFailed,
  RequestAnswered() => l.requestAnswered,
  RequestDismissed() => approvals ? l.requestDenied : l.requestSkipped,
  RequestCancelled() => l.chatCancelled,
  RequestPending() => '',
};

/// No active controls, even for an interrupted request in an old snapshot.
class ResolvedRequest extends StatelessWidget {
  const ResolvedRequest({required this.request, required this.state, super.key});
  final AgentRequest request;
  final RequestState state;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final result = switch ((request, state)) {
      (ChoiceRequest(:final options), RequestChosen(:final option))
          when option >= 0 && option < options.length =>
        options[option],
      (AccountChoiceRequest(:final accounts), RequestChosen(:final option))
          when option >= 0 && option < accounts.length =>
        accounts[option],
      (QuestionsRequest(:final questions), RequestReplied()) => _repliedLabel(l, questions, state),
      (_, RequestPending()) => l.chatCancelled,
      _ => _resolved(l, state, approvals: request is ApprovalRequest),
    };
    return TRChatRequestCard(
      icon: LucideIcons.messageSquare,
      title: switch (request) {
        ApprovalRequest(tool: 'capsule_capture') => l.activityCaptureCapsule,
        ApprovalRequest(tool: 'capsule_save') => l.activitySaveCapsule,
        ApprovalRequest(:final action, :final tool) => action ?? tool,
        ChoiceRequest(:final question) => question,
        QuestionsRequest(:final questions) => _questionsTitle(l, questions),
        AccountChoiceRequest() => l.requestAccountTitle,
        BrowserHelpRequest(:final origin) => l.requestHelp(_host(origin)),
        CredentialRequest(:final name) => name,
        VerificationRequest(:final origin) => _host(origin),
        McpConnectRequest(:final title) => title,
        McpFormRequest(:final message) => message,
        McpLinkRequest(:final server) => l.requestOpenPageTitle(server),
        UnknownRequest(:final kind) => l.requestUnsupported(kind),
      },
      resolvedLabel: result,
    );
  }
}

class _VerificationCard extends StatefulWidget {
  const _VerificationCard({
    required this.id,
    required this.request,
    required this.state,
    required this.responder,
    super.key,
  });
  final String id;
  final VerificationRequest request;
  final RequestState state;
  final RequestResponder responder;

  @override
  State<_VerificationCard> createState() => _VerificationCardState();
}

class _VerificationCardState extends State<_VerificationCard> {
  final _code = TextEditingController();
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.state is RequestPending) _focus.requestFocus();
    });
  }

  bool _sent = false;
  bool _invalid = false;

  @override
  void dispose() {
    _focus.dispose();
    _code.dispose();
    super.dispose();
  }

  void _submit() {
    if (_sent || widget.state is! RequestPending) return;
    final code = _code.text.replaceAll(RegExp(r'\s'), '');
    if (!RegExp(r'^[a-zA-Z0-9]{4,12}$').hasMatch(code)) {
      setState(() => _invalid = true);
      return;
    }
    final box = nacl.SealedBox(nacl.PublicKey(Uint8List.fromList(widget.request.publicKey)));
    final sealed = box.encrypt(utf8.encode(code));
    _code.clear();
    setState(() => _sent = true);
    widget.responder.verify(widget.id, sealed);
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    return TRChatRequestCard(
      title: context.l10n.requestCodeTitle,
      icon: LucideIcons.shieldCheck,
      eyebrow: _host(r.origin),
      resolvedLabel: widget.state is RequestPending
          ? null
          : widget.state is RequestAnswered
          ? context.l10n.requestCodeSent
          : _resolved(context.l10n, widget.state),
      body: AutofillGroup(
        onDisposeAction: AutofillContextAction.cancel,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: TRSpacing.small,
          children: [
            TRTextField(
              label: context.l10n.requestOneTimeCode,
              controller: _code,
              obscureText: true,
              maxLines: 1,
              focusNode: _focus,
              enabled: !_sent,
              autofillHints: const [AutofillHints.oneTimeCode],
              errorText: _invalid ? context.l10n.requestEnterLettersOrDigits : null,
              helperText: context.l10n.requestCodeReassurance,
              onChanged: (_) {
                if (_invalid) setState(() => _invalid = false);
              },
              onEditingComplete: _code.clearComposing,
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      secondaryActions: [
        TRButton(
          appearance: TRAppearance.ghost,
          onPressed: _sent
              ? null
              : () {
                  _code.clear();
                  widget.responder.dismiss(widget.id);
                },
          child: Text(context.l10n.requestNotNow),
        ),
      ],
      actions: [
        TRButton(
          intent: TRIntent.primary,
          loading: _sent,
          onPressed: _sent ? null : _submit,
          child: Text(context.l10n.requestVerify),
        ),
      ],
    );
  }
}

/// Credential form. Values live only in this widget's controllers until they
/// are sent; they are cleared right after and never stored in the app.
class _CredentialCard extends StatefulWidget {
  const _CredentialCard({
    super.key,
    required this.id,
    required this.request,
    required this.state,
    required this.responder,
  });

  final String id;
  final CredentialRequest request;
  final RequestState state;
  final RequestResponder responder;

  @override
  State<_CredentialCard> createState() => _CredentialCardState();
}

class _CredentialCardState extends State<_CredentialCard> {
  String _fieldLabel(CredentialField field) => switch ((field.name, field.label)) {
    ('username', 'Username or email') => context.l10n.vaultUsernameOrEmail,
    ('password', 'Password') => context.l10n.authPassword,
    ('token', 'API token') => context.l10n.vaultAPIToken,
    _ => field.label,
  };
  final _first = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.state is RequestPending) _first.requestFocus();
    });
  }

  late final Map<String, TextEditingController> _fields = {
    for (final f in widget.request.fields) f.name: TextEditingController(),
  };
  String? _error;
  bool _sent = false;

  @override
  void dispose() {
    _first.dispose();
    for (final c in _fields.values) {
      c.clear();
      c.dispose();
    }
    super.dispose();
  }

  void _submit() {
    if (_sent) return;
    for (final f in widget.request.fields) {
      if (!f.optional && _fields[f.name]!.text.isEmpty) {
        setState(() => _error = context.l10n.requestRequiredField(_fieldLabel(f)));
        return;
      }
    }
    final values = {
      for (final f in widget.request.fields)
        if (_fields[f.name]!.text.isNotEmpty) f.name: _fields[f.name]!.text,
    };
    widget.responder.submitCredential(widget.id, values);
    for (final c in _fields.values) {
      c.clear();
    }
    setState(() {
      _error = null;
      _sent = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    final pending = widget.state is RequestPending;
    final title = r.secretKind == 'login'
        ? context.l10n.requestSignInTitle(r.name.toString())
        : context.l10n.requestAccessTitle(r.name.toString());
    return TRChatRequestCard(
      icon: LucideIcons.keyRound,
      eyebrow: _host(r.origin),
      title: title,
      resolvedLabel: pending ? null : _resolved(context.l10n, widget.state),
      resolvedIcon: widget.state is RequestStored ? LucideIcons.lockKeyhole : null,
      body: AutofillGroup(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: TRSpacing.medium,
          children: [
            for (final (i, f) in r.fields.indexed)
              TRTextField(
                label: f.optional ? context.l10n.requestOptionalField(_fieldLabel(f)) : _fieldLabel(f),
                controller: _fields[f.name],
                obscureText: f.secret,
                maxLines: 1,
                focusNode: i == 0 ? _first : null,
                autofillHints: switch (f.name) {
                  'username' || 'email' => const [AutofillHints.username],
                  'password' => const [AutofillHints.password],
                  _ => null,
                },
                enabled: !_sent,
                helperText: i == r.fields.length - 1 ? context.l10n.requestVaultReassurance : null,
                textInputAction: i == r.fields.length - 1 ? TextInputAction.done : TextInputAction.next,
                onEditingComplete: i == r.fields.length - 1 ? _fields[f.name]?.clearComposing : null,
                onSubmitted: i == r.fields.length - 1 ? (_) => _submit() : null,
              ),
            if (_error != null) TRText(_error!, variant: TRTextVariant.bodySm, color: TRTextColor.danger),
          ],
        ),
      ),
      secondaryActions: [
        TRButton(
          appearance: TRAppearance.ghost,
          onPressed: _sent ? null : () => widget.responder.dismiss(widget.id),
          child: Text(context.l10n.requestNotNow),
        ),
      ],
      actions: [
        TRButton(
          intent: TRIntent.primary,
          loading: _sent,
          onPressed: _sent ? null : _submit,
          leading: const Icon(LucideIcons.lockKeyhole),
          child: Text(r.signIn ? context.l10n.requestSaveSignIn : context.l10n.requestSaveToVault),
        ),
      ],
    );
  }
}

/// Connect a service the assistant added: sign in (OAuth) or enter a token.
/// The credential goes to the server's MCP API (and on to the vault); the
/// chat only learns that it is connected.
class _McpConnectCard extends StatefulWidget {
  const _McpConnectCard({
    required this.id,
    required this.request,
    required this.state,
    required this.responder,
  });

  final String id;
  final McpConnectRequest request;
  final RequestState state;
  final RequestResponder responder;

  @override
  State<_McpConnectCard> createState() => _McpConnectCardState();
}

class _McpConnectCardState extends State<_McpConnectCard> {
  final _token = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _token.clear();
    _token.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    if (_busy) return;
    final r = widget.request;
    setState(() => _busy = true);
    bool connected;
    try {
      final api = widget.responder.api;
      switch (r.auth) {
        case 'oauth':
          await signInMcp(api, r.server);
          connected = true;
        case 'token':
          final s = await api.setMcpToken(r.server, _token.text.trim());
          connected = s.status == 'connected';
        default:
          final s = await api.refreshMcp(r.server);
          connected = s.status == 'connected';
      }
    } on Exception {
      connected = false;
    }
    if (!mounted) return;
    _token.clear();
    if (connected) {
      widget.responder.connected(widget.id);
    } else {
      widget.responder.connectionFailed(widget.id);
    }
    setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    final pending = widget.state is RequestPending;
    final host = Uri.tryParse(r.url)?.host ?? r.url;
    return TRChatRequestCard(
      icon: LucideIcons.plug,
      eyebrow: host,
      title: context.l10n.requestConnectService(r.title.toString()),
      description: r.auth == 'oauth' ? context.l10n.requestVaultReassurance : null,
      resolvedLabel: pending ? null : _resolved(context.l10n, widget.state),
      body: r.auth == 'token'
          ? TRTextField(
              label: context.l10n.requestAccessToken,
              controller: _token,
              obscureText: true,
              maxLines: 1,
              helperText: context.l10n.requestVaultReassurance,
              onEditingComplete: _token.clearComposing,
              onSubmitted: (_) => _connect(),
            )
          : null,
      secondaryActions: [
        TRButton(
          appearance: TRAppearance.ghost,
          onPressed: _busy ? null : () => widget.responder.dismiss(widget.id),
          child: Text(context.l10n.requestNotNow),
        ),
      ],
      actions: [
        TRButton(
          intent: TRIntent.primary,
          loading: _busy,
          onPressed: _busy ? null : _connect,
          leading: Icon(r.auth == 'oauth' ? LucideIcons.externalLink : LucideIcons.plug),
          child: Text(r.auth == 'oauth' ? context.l10n.authSignIn : context.l10n.requestConnect),
        ),
      ],
    );
  }
}

/// A question from a connected service while it runs a tool. The answer goes
/// back to that service only; the chat keeps that it was answered.
class _McpFormCard extends StatefulWidget {
  const _McpFormCard({required this.id, required this.request, required this.state, required this.responder});

  final String id;
  final McpFormRequest request;
  final RequestState state;
  final RequestResponder responder;

  @override
  State<_McpFormCard> createState() => _McpFormCardState();
}

class _McpFormCardState extends State<_McpFormCard> {
  late final Map<String, TextEditingController> _text = {
    for (final f in widget.request.fields)
      if (f.kind == 'string' || f.kind == 'number' || f.kind == 'integer')
        f.name: TextEditingController(text: f.defaultValue?.toString() ?? ''),
  };
  late final Map<String, Object?> _values = {
    for (final f in widget.request.fields)
      if (!_text.containsKey(f.name)) f.name: f.defaultValue ?? (f.kind == 'boolean' ? false : null),
  };
  String? _error;
  bool _sent = false;

  @override
  void dispose() {
    for (final c in _text.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _submit() {
    final out = <String, Object?>{};
    for (final f in widget.request.fields) {
      Object? v;
      final text = _text[f.name]?.text.trim();
      switch (f.kind) {
        case 'number':
          v = text == null || text.isEmpty ? null : num.tryParse(text);
          if (text != null && text.isNotEmpty && v == null) {
            return setState(() => _error = context.l10n.requestNumberRequired(f.label.toString()));
          }
        case 'integer':
          v = text == null || text.isEmpty ? null : int.tryParse(text);
          if (text != null && text.isNotEmpty && v == null) {
            return setState(() => _error = context.l10n.requestIntegerRequired(f.label.toString()));
          }
        case 'string':
          v = text == null || text.isEmpty ? null : text;
        default:
          v = _values[f.name];
      }
      if (f.required && (v == null || (v is List && v.isEmpty))) {
        return setState(() => _error = context.l10n.requestRequiredField(f.label.toString()));
      }
      if (v != null) out[f.name] = v;
    }
    widget.responder.submitForm(widget.id, out);
    setState(() {
      _error = null;
      _sent = true;
    });
  }

  Widget _field(FormFieldSpec f) {
    final label = f.required ? f.label : context.l10n.requestOptionalField(f.label.toString());
    switch (f.kind) {
      case 'boolean':
        return Row(
          spacing: TRSpacing.medium,
          children: [
            TRSwitch(
              checked: _values[f.name] == true,
              onCheckedChange: (v) => setState(() => _values[f.name] = v),
              semanticLabel: f.label,
            ),
            Expanded(child: TRText(label)),
          ],
        );
      case 'choice':
        return TRSelect<String>.controlled(
          presentation: TRSelectPresentation.adaptive(context),
          label: label,
          width: double.infinity,
          value: _values[f.name] as String?,
          placeholder: context.l10n.requestChoose,
          items: [for (final (v, l) in f.options) TRSelectItem(value: v, label: l)],
          onValueChange: (v) => setState(() => _values[f.name] = v),
        );
      case 'multi_choice':
        final selected = ((_values[f.name] as List?) ?? const []).cast<String>().toSet();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: TRSpacing.small,
          children: [
            TRText(label, variant: TRTextVariant.label),
            TRChatRequestOptions(
              multiple: true,
              enabled: !_sent,
              options: [for (final (_, l) in f.options) l],
              selected: {
                for (final (i, (v, _)) in f.options.indexed)
                  if (selected.contains(v)) i,
              },
              onSelect: (i) {
                final v = f.options[i].$1;
                setState(
                  () => _values[f.name] =
                      (selected.contains(v) ? ({...selected}..remove(v)) : {...selected, v}).toList(),
                );
              },
            ),
          ],
        );
      default:
        return TRTextField(
          label: label,
          controller: _text[f.name],
          helperText: f.description,
          keyboardType: f.kind == 'string' ? null : TextInputType.number,
          maxLines: 1,
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    final pending = widget.state is RequestPending;
    return TRChatRequestCard(
      icon: LucideIcons.messageSquareText,
      eyebrow: context.l10n.requestServiceQuestion(r.server.toString()),
      title: r.message,
      resolvedLabel: pending ? null : _resolved(context.l10n, widget.state),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.medium,
        children: [
          for (final f in r.fields) _field(f),
          TRText(
            context.l10n.requestYourAnswerGoesToThisServiceOnly,
            variant: TRTextVariant.caption,
            color: TRTextColor.muted,
          ),
          if (_error != null) TRText(_error!, variant: TRTextVariant.bodySm, color: TRTextColor.danger),
        ],
      ),
      secondaryActions: [
        TRButton(
          appearance: TRAppearance.ghost,
          onPressed: _sent ? null : () => widget.responder.dismiss(widget.id),
          child: Text(context.l10n.requestDecline),
        ),
      ],
      actions: [
        TRButton(
          intent: TRIntent.primary,
          loading: _sent,
          onPressed: _sent ? null : _submit,
          child: Text(context.l10n.requestSend),
        ),
      ],
    );
  }
}

String _questionsTitle(AppLocalizations l, List<Question> questions) =>
    questions.length == 1 ? questions.single.question : l.requestQuestions(questions.length);

/// What was answered, in question order; a skipped question reads as such.
String _repliedLabel(AppLocalizations l, List<Question> questions, RequestState state) {
  if (state is! RequestReplied || state.answers.length != questions.length) return _resolved(l, state);
  String one(Question q, QuestionAnswer a) {
    final parts = [
      for (final i in a.selected)
        if (i >= 0 && i < q.options.length) q.options[i],
      if (a.other case final text? when text.isNotEmpty) text,
    ];
    return parts.isEmpty ? l.requestSkipped : parts.join(', ');
  }

  return [for (final (i, q) in questions.indexed) one(q, state.answers[i])].join(' · ');
}

/// One or more questions, one at a time. Circular tabs move between them
/// freely; nothing is sent until the last step, so the agent gets every
/// answer in one turn. A single plain question answers on the first tap.
class _QuestionsCard extends StatefulWidget {
  const _QuestionsCard({
    required this.id,
    required this.questions,
    required this.state,
    required this.responder,
    required this.resolvedLabel,
    this.legacy = false,
    super.key,
  });

  final String id;
  final List<Question> questions;

  /// A plain `choice` request: one tap answers it and Skip dismisses it.
  final bool legacy;
  final RequestState state;
  final RequestResponder responder;
  final String? resolvedLabel;

  @override
  State<_QuestionsCard> createState() => _QuestionsCardState();
}

class _QuestionsCardState extends State<_QuestionsCard> {
  int _current = 0;
  bool _sent = false;
  late final List<Set<int>> _selected = [for (final _ in widget.questions) <int>{}];
  late final List<TextEditingController?> _other = [
    for (final q in widget.questions) q.other ? TextEditingController() : null,
  ];

  /// Questions the reader moved past without answering.
  final Set<int> _skipped = {};

  @override
  void initState() {
    super.initState();
    for (final (i, c) in _other.indexed) {
      c?.addListener(() {
        if (!mounted) return;
        setState(() {
          // A typed answer replaces a single choice; it adds to several.
          if (c.text.trim().isNotEmpty) {
            _skipped.remove(i);
            if (!widget.questions[i].multiple) _selected[i].clear();
          }
        });
      });
    }
  }

  @override
  void dispose() {
    for (final c in _other) {
      c?.dispose();
    }
    super.dispose();
  }

  bool _answered(int i) => _selected[i].isNotEmpty || (_other[i]?.text.trim().isNotEmpty ?? false);

  QuestionAnswer _answer(int i) {
    final text = _other[i]?.text.trim();
    return QuestionAnswer(
      selected: _selected[i].toList()..sort(),
      other: text == null || text.isEmpty ? null : text,
    );
  }

  /// The next question still open, after the current one first.
  int? _nextOpen() {
    final n = widget.questions.length;
    for (var step = 1; step < n; step++) {
      final i = (_current + step) % n;
      if (!_answered(i) && !_skipped.contains(i)) return i;
    }
    return null;
  }

  void _advance() {
    final next = _nextOpen();
    if (next == null) return _submit();
    setState(() => _current = next);
  }

  void _submit() {
    if (_sent) return;
    setState(() => _sent = true);
    widget.responder.answer(widget.id, [for (var i = 0; i < widget.questions.length; i++) _answer(i)]);
  }

  void _select(int option) {
    final q = widget.questions[_current];
    if (_legacyChoice) {
      setState(() => _sent = true);
      widget.responder.choose(widget.id, option);
      return;
    }
    setState(() {
      _skipped.remove(_current);
      final chosen = _selected[_current];
      if (q.multiple) {
        if (!chosen.remove(option)) chosen.add(option);
      } else {
        chosen
          ..clear()
          ..add(option);
        _other[_current]?.clear();
      }
    });
    if (!q.multiple) _advance();
  }

  void _skip() {
    if (_legacyChoice) {
      widget.responder.dismiss(widget.id);
      return;
    }
    setState(() {
      _selected[_current].clear();
      _other[_current]?.clear();
      _skipped.add(_current);
    });
    _advance();
  }

  bool get _legacyChoice => widget.legacy;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final questions = widget.questions;
    final q = questions[_current];
    final other = _other[_current];
    final last = _nextOpen() == null;
    final steps = questions.length > 1;
    return TRChatRequestCard(
      icon: LucideIcons.messageCircleQuestionMark,
      title: widget.resolvedLabel == null ? q.question : _questionsTitle(l, questions),
      header: steps
          ? TRChatRequestSteps(
              count: questions.length,
              current: _current,
              answered: {
                for (var i = 0; i < questions.length; i++)
                  if (_answered(i)) i,
              },
              semanticLabels: [for (final q in questions) q.question],
              label: l.requestStep(_current + 1, questions.length),
              onSelect: (i) => setState(() => _current = i),
            )
          : null,
      resolvedLabel: widget.resolvedLabel,
      body: TRChatRequestOptions(
        key: ValueKey(_current),
        options: q.options,
        selected: _selected[_current],
        onSelect: _select,
        multiple: q.multiple,
        enabled: !_sent,
        otherController: other,
        otherPlaceholder: other == null ? null : l.requestOtherAnswer,
        onOtherSubmitted: other == null ? null : (_) => _answered(_current) ? _advance() : null,
      ),
      secondaryActions: [
        TRButton(appearance: TRAppearance.ghost, onPressed: _sent ? null : _skip, child: Text(l.requestSkip)),
      ],
      actions: [
        // A single choice answers on tap; the button is for typed or
        // multiple answers.
        if (!widget.legacy && (q.multiple || q.other || steps))
          TRButton(
            intent: TRIntent.primary,
            loading: _sent,
            onPressed: _sent || !_answered(_current) ? null : _advance,
            child: Text(last ? l.requestSend : l.requestNext),
          ),
      ],
    );
  }
}
