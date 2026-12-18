import 'package:agent_app/src/l10n/localization.dart';

import 'dart:convert';
import 'dart:typed_data';

import 'package:pinenacl/x25519.dart' as nacl;

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import 'activity.dart' show describeAction, repairAction;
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
  void submitForm(String request, Map<String, Object?> values);
  void linkDone(String request);
  void deny(String request);
  void choose(String request, int option);
  void dismiss(String request);
  void verify(String request, List<int> sealedCode);
  void submitCredential(String request, Map<String, String> fields);
}

/// A request from the agent in the transcript: pending, it asks; resolved,
/// it collapses to one line.
// Match only the built-in browser prompts. Custom questions, account names
// and model-provided prose must retain their original text and choice index.
extension BrowserMessages on AppLocalizations {
  static const methodSuffix = ' needs to confirm it’s you. How would you like to verify?';
  static const phoneStart = 'Check your phone for a sign-in from ';
  static const phoneEnd = '. Approve only if it matches your request, then check the result here.';
  static const pointer = 'Mini-app (pointer only). Do not enter private information. ';

  String browserPrompt(String text) {
    if (text.endsWith(methodSuffix)) {
      return verifyMethod(text.substring(0, text.length - methodSuffix.length));
    }
    if (text.startsWith(phoneStart) && text.endsWith(phoneEnd)) {
      return verifyPhone(text.substring(phoneStart.length, text.length - phoneEnd.length));
    }
    if (text.startsWith(pointer)) return miniAppPointerOnly(text.substring(pointer.length));
    final account = RegExp(r'\nWhich account should I use on ([^\n]+)\?$').firstMatch(text);
    if (account != null) return text.substring(0, account.start + 1) + verifyAccount(account[1]!);
    final mini = RegExp(r'^Verify (.+) at (\S+) for this mini-app only$').firstMatch(text);
    if (mini != null) return verifyMiniApp(mini[1]!, mini[2]!);
    return text;
  }

  String choice(ChoiceRequest request, String value) {
    if (request.question.endsWith(methodSuffix)) {
      return switch (value) {
        'Authenticator app' => verifyAuthenticator,
        'Text message' => verifyText,
        'Email' => verifyEmail,
        'Phone prompt' => verifyPrompt,
        _ => value,
      };
    }
    if (request.question.startsWith(phoneStart) &&
        request.question.endsWith(phoneEnd) &&
        value == 'Check sign-in') {
      return verifyCheck;
    }
    return value;
  }
}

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
      final ChoiceRequest r => TRChatRequestCard(
        maxWidth: TRMeasurements.overlayWidthMd,
        icon: LucideIcons.messageCircleQuestionMark,
        title: context.l10n.browserPrompt(r.question),
        resolvedLabel: pending
            ? null
            : switch (state) {
                RequestChosen(:final option) when option >= 0 && option < r.options.length =>
                  context.l10n.choice(r, r.options[option]),
                _ => _resolved(context.l10n, state),
              },
        body: Wrap(
          spacing: TRSpacing.small,
          runSpacing: TRSpacing.small,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final (i, o) in r.options.indexed)
              TRButton(
                appearance: TRAppearance.outline,
                onPressed: () => responder.choose(id, i),
                child: Text(context.l10n.choice(r, o)),
              ),
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: () => responder.dismiss(id),
              child: Text(context.l10n.requestSkip),
            ),
          ],
        ),
      ),
      final BrowserHelpRequest r => TRChatRequestCard(
        icon: LucideIcons.globe,
        title: context.l10n.requestHelp(r.origin.toString()),
        resolvedLabel: pending
            ? null
            : state is RequestAnswered
            ? context.l10n.requestControlReturned
            : context.l10n.chatCancelled,
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: TRSpacing.small,
          children: [
            TRText(context.l10n.browserPrompt(r.reason)),
            TRText(context.l10n.requestResume(r.resume.toString()), variant: TRTextVariant.bodySm),
            TRText(context.l10n.requestAGENTIsPausedOnlyYouCanSee, variant: TRTextVariant.bodySm),
          ],
        ),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => responder.dismiss(id),
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: () => showTRDialog<void>(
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
        title: context.l10n.requestOpenPageTitle(r.server.toString()),
        description: '${r.message}\n${Uri.tryParse(r.url)?.host ?? r.url}',
        resolvedLabel: pending ? null : _resolved(context.l10n, state),
        body: TRText(r.url, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => responder.dismiss(id),
            child: Text(context.l10n.requestDecline),
          ),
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
        actions: [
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
    final repair = request.tool == 'env_repair' && args is Map ? args['level'] : null;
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
        repairAction(repair, context.l10n) ??
        switch (request.tool) {
          'env_exec' => context.l10n.requestRunCommand,
          'env_write_file' => context.l10n.requestWriteFile,
          'env_snapshot' => context.l10n.requestSaveSnapshot,
          'skill_write' => context.l10n.requestSaveSkill,
          'skill_delete' => context.l10n.requestDeleteSkill,
          'skill_install' => context.l10n.requestInstallSkill,
          'skill_read' => context.l10n.requestReadSkill,
          'mcp_add' => context.l10n.activityConnectAService,
          'browser_click' => context.l10n.requestClickOnThePage,
          'browser_type' => context.l10n.requestEnterTextOnThePage,
          'browser_press' => context.l10n.requestSendAKeystroke,
          'browser_login' => context.l10n.authSignIn,
          'env_read_file' => context.l10n.requestReadFile,
          'env_list_dir' => context.l10n.requestListFiles,
          'env_list' => context.l10n.requestListWorkspaces,
          'env_status' => context.l10n.requestCheckWorkspaceStatus,
          'app_list' ||
          'app_save' ||
          'dry_run' ||
          'runtime_run' ||
          'files_list' ||
          'files_read' ||
          'files_write' ||
          'fetch' ||
          'device_location' ||
          'browser_submit' ||
          'browser_upload' ||
          'browser_download' ||
          'browser_request_help' ||
          'browser_open' ||
          'browser_back' ||
          'browser_snapshot' ||
          'browser_screenshot' ||
          'browser_scroll' ||
          'browser_close' => describeAction(request.tool, args, messages: context.l10n).label,
          _ => request.tool.replaceAll('_', ' '),
        };
    final impact = switch (repair) {
      'kill_processes' => context.l10n.requestThisStopsEveryProcessStartedByAGENT,
      'restart' => context.l10n.requestRunningProcessesWillStopFilesOnDisk,
      'rollback' => context.l10n.requestThisRestoresTheSystemFromASnapshot,
      'rebuild' => context.l10n.requestThisRemovesInstalledPackagesAndSystemChanges,
      _ => null,
    };
    final target = env == null
        ? title
        : context.l10n.requestActionInEnvironment((title).toString(), (env).toString());
    final destructive =
        repair == 'rollback' ||
        repair == 'rebuild' ||
        request.tool == 'skill_delete' ||
        request.tool == 'schedule_delete';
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
            trailing: CopyIconButton(text: code),
          ),
        ),
      );
      final simpleRepair =
          (repair == 'kill_processes' || repair == 'restart') &&
          env != null &&
          args is Map &&
          args.length == 2;
      body = simpleRepair
          ? TRCollapsible(trigger: Text(context.l10n.requestRequestDetails), content: preview)
          : preview;
    }
    return TRChatRequestCard(
      maxWidth: TRMeasurements.overlayWidthMd,
      icon: schedule ? LucideIcons.calendarClock : LucideIcons.shieldQuestionMark,
      intent: destructive ? TRIntent.danger : TRIntent.warning,
      title: pending ? '$target?' : target,
      description:
          impact ??
          switch (request.tool) {
            'env_write_file' => context.l10n.requestAnExistingFileAtThisPathWill,
            'env_exec' when env != null => null,
            'skill_delete' => context.l10n.requestThisRemovesASavedSkill,
            'browser_click' ||
            'browser_press' ||
            'browser_type' => context.l10n.requestThisMaySubmitInformationOrChangeSomething,
            'app_save' => context.l10n.approvalAppInstall,
            'browser_login' when args is Map && args.containsKey('destination') =>
              context.l10n.approvalBrowserLogin(args['account'].toString(), args['destination'].toString()),
            'browser_submit' || 'browser_upload' || 'browser_download' => context.l10n.approvalTransfer,
            'runtime_run' when args is Map && args['script'] is Map => [
              context.l10n.approvalRuntime(
                jsonEncode(args['script']['read']),
                jsonEncode(args['script']['write']),
                jsonEncode(args['script']['fetch']),
              ),
              if (args['script']['browser'] != null)
                context.l10n.approvalBrowser(jsonEncode(args['script']['browser'])),
              if (args['record_browser'] == true) context.l10n.approvalRecording,
            ].join(' '),
            'fetch' when args is Map && args['url'] is String =>
              (args['credential'] is String
                  ? context.l10n.approvalSendAuthenticated
                  : context.l10n.approvalSend)(args['method']?.toString() ?? 'GET', args['url'] as String),
            'files_read' ||
            'files_write' ||
            'files_list' ||
            'app_list' ||
            'dry_run' => context.l10n.approvalAccess,
            _ =>
              request.action == null
                  ? null
                  : switch (request.summary) {
                      'This service describes the action as read-only.' => context.l10n.approvalReadOnly,
                      'This may change data or send information outside AGENT. Review the details before allowing it.' =>
                        context.l10n.approvalExternal,
                      _ => request.summary,
                    },
          },
      resolvedLabel: pending ? null : _resolved(context.l10n, state, approvals: true),
      resolvedIcon: state is RequestApproved ? LucideIcons.check : LucideIcons.ban,
      body: body,
      actions: [
        TRButton(
          appearance: TRAppearance.outline,
          onPressed: () => responder.deny(id),
          child: Text(context.l10n.requestDeny),
        ),
        TRButton(
          intent: destructive ? TRIntent.danger : TRIntent.primary,
          onPressed: () => responder.approve(id),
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

String _resolved(AppLocalizations l, RequestState state, {bool approvals = false}) => switch (state) {
  RequestApproved() => l.requestAllowed,
  RequestDenied() => l.requestDenied,
  RequestChosen() => l.requestAnswered,
  RequestStored() => l.requestSavedToTheVault,
  RequestConnected() => l.requestConnected,
  RequestAnswered() => l.requestAnswered,
  RequestDismissed() => approvals ? l.requestDenied : l.requestSkipped,
  RequestCancelled() => l.chatCancelled,
  RequestPending() => '',
};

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
      title: context.l10n.requestVerifyYourSignIn,
      icon: LucideIcons.shieldCheck,
      description: [
        context.l10n.browserPrompt(r.purpose),
        context.l10n.requestVerificationCode(r.origin.toString()),
        if (r.retry) context.l10n.requestTheSiteStillAsksForACode,
      ].join('\n'),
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
            TRText(switch (r.method) {
              'Authenticator app' => context.l10n.requestOpenYourAuthenticatorAppAndEnterThe,
              'Text message' => context.l10n.requestEnterTheLatestCodeTheSiteSent,
              'Email' => context.l10n.requestEnterTheLatestCodeFromTheSign,
              _ => context.l10n.requestCheckYourAuthenticatorAppTextMessagesOr,
            }, variant: TRTextVariant.bodySm),
            TRTextField(
              label: context.l10n.requestOneTimeCode,
              controller: _code,
              obscureText: true,
              maxLines: 1,
              focusNode: _focus,
              enabled: !_sent,
              autofillHints: const [AutofillHints.oneTimeCode],
              errorText: _invalid ? context.l10n.requestEnterLettersOrDigits : null,
              helperText: context.l10n.requestUsedOnceNotSavedInChatOr,
              onChanged: (_) {
                if (_invalid) setState(() => _invalid = false);
              },
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      actions: [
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
    final purpose = r.purpose.trim();
    return TRChatRequestCard(
      icon: LucideIcons.keyRound,
      title: title,
      description: [
        if (purpose.isNotEmpty && purpose != title) purpose,
        if (r.signIn) ...[
          context.l10n.requestVaultLogin(r.origin.toString()),
          context.l10n.requestIfTheSiteAsksForACode,
        ] else
          context.l10n.requestVaultAccess(r.origin.toString()),
      ].join('\n'),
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
                onSubmitted: i == r.fields.length - 1 ? (_) => _submit() : null,
              ),
            if (_error != null) TRText(_error!, variant: TRTextVariant.bodySm, color: TRTextColor.danger),
          ],
        ),
      ),
      actions: [
        TRButton(
          appearance: TRAppearance.ghost,
          onPressed: _sent ? null : () => widget.responder.dismiss(widget.id),
          child: Text(context.l10n.requestNotNow),
        ),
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
  String? _error;

  @override
  void dispose() {
    _token.clear();
    _token.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    final r = widget.request;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final api = widget.responder.api;
      switch (r.auth) {
        case 'oauth':
          await signInMcp(api, r.server);
        case 'token':
          final s = await api.setMcpToken(r.server, _token.text.trim());
          _token.clear();
          if (s.status != 'connected') {
            throw ApiException(0, s.lastError ?? currentMessages.requestTheTokenWasNotAccepted);
          }
        default:
          final s = await api.refreshMcp(r.server);
          if (s.status != 'connected') {
            throw ApiException(0, s.lastError ?? currentMessages.requestTheServiceDidNotAnswer);
          }
      }
      widget.responder.connected(widget.id);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    final pending = widget.state is RequestPending;
    final host = Uri.tryParse(r.url)?.host ?? r.url;
    return TRChatRequestCard(
      icon: LucideIcons.plug,
      title: context.l10n.requestConnectService(r.title.toString()),
      description: '${r.purpose}\n$host',
      resolvedLabel: pending ? null : _resolved(context.l10n, widget.state),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.medium,
        children: [
          if (r.auth == 'token')
            TRTextField(
              label: context.l10n.requestAccessToken,
              controller: _token,
              obscureText: true,
              maxLines: 1,
              helperText: context.l10n.requestSavedInTheVaultTheAssistantCan,
              onSubmitted: (_) => _connect(),
            )
          else if (r.auth == 'oauth')
            TRText(
              context.l10n.requestSignInOpensInANewWindow,
              variant: TRTextVariant.bodySm,
              color: TRTextColor.muted,
            ),
          if (_error != null) TRText(_error!, variant: TRTextVariant.bodySm, color: TRTextColor.danger),
        ],
      ),
      actions: [
        TRButton(
          appearance: TRAppearance.ghost,
          onPressed: _busy ? null : () => widget.responder.dismiss(widget.id),
          child: Text(context.l10n.requestNotNow),
        ),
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
            Wrap(
              spacing: TRSpacing.small,
              runSpacing: TRSpacing.small,
              children: [
                for (final (v, l) in f.options)
                  TRToggle(
                    pressed: selected.contains(v),
                    onPressedChange: (on) => setState(
                      () => _values[f.name] = (on ? ({...selected, v}) : ({...selected}..remove(v))).toList(),
                    ),
                    child: Text(l),
                  ),
              ],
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
      maxWidth: TRMeasurements.overlayWidthMd,
      icon: LucideIcons.messageSquareText,
      title: context.l10n.requestServiceQuestion(r.server.toString()),
      description: r.message,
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
      actions: [
        TRButton(
          appearance: TRAppearance.ghost,
          onPressed: _sent ? null : () => widget.responder.dismiss(widget.id),
          child: Text(context.l10n.requestDecline),
        ),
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
