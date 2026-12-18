import 'dart:convert';
import 'dart:typed_data';

import 'package:pinenacl/x25519.dart' as nacl;

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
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
        title: r.question,
        resolvedLabel: pending
            ? null
            : switch (state) {
                RequestChosen(:final option) when option >= 0 && option < r.options.length =>
                  r.options[option],
                _ => _resolved(state),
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
                child: Text(o),
              ),
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: () => responder.dismiss(id),
              child: const Text('Skip'),
            ),
          ],
        ),
      ),
      final BrowserHelpRequest r => TRChatRequestCard(
        icon: LucideIcons.globe,
        title: 'Your help is needed on ${r.origin}',
        resolvedLabel: pending
            ? null
            : state is RequestAnswered
            ? 'Control returned'
            : 'Cancelled',
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: TRSpacing.small,
          children: [
            TRText(r.reason),
            TRText('After you return control: ${r.resume}', variant: TRTextVariant.bodySm),
            const TRText(
              'AGENT is paused. Only you can see and control this tab for up to 10 minutes. Cancel to close it.',
              variant: TRTextVariant.bodySm,
            ),
          ],
        ),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => responder.dismiss(id),
            child: const Text('Cancel'),
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: () => showTRDialog<void>(
              context: context,
              builder: (_) => BrowserViewer(request: r, id: id, api: responder.api),
            ),
            child: const Text('Open browser'),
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
        title: '${r.server} asks you to open a page',
        description: '${r.message}\n${Uri.tryParse(r.url)?.host ?? r.url}',
        resolvedLabel: pending ? null : _resolved(state),
        body: TRText(r.url, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => responder.dismiss(id),
            child: const Text('Decline'),
          ),
          TRButton(
            appearance: TRAppearance.outline,
            leading: const Icon(LucideIcons.externalLink),
            onPressed: () => launchUrl(Uri.parse(r.url), webOnlyWindowName: '_blank'),
            child: const Text('Open page'),
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: () => responder.linkDone(id),
            child: const Text("I'm done"),
          ),
        ],
      ),
      UnknownRequest(:final kind) => TRChatRequestCard(
        icon: LucideIcons.circleHelp,
        title: 'The agent asked for something this app cannot show ($kind).',
        resolvedLabel: pending ? null : _resolved(state),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => responder.dismiss(id),
            child: const Text('Dismiss'),
          ),
        ],
      ),
    };
  }
}

/// One action name for the activity row and its approval card.
String? repairAction(Object? level) => switch (level) {
  'kill_processes' => 'Stop agent processes',
  'restart' => 'Restart environment',
  'rollback' => 'Restore snapshot',
  'rebuild' => 'Rebuild environment',
  _ => null,
};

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
                'schedule_create' => 'Schedule this task',
                'schedule_update' => 'Update scheduled task',
                'schedule_run' => 'Run task now',
                'schedule_pause' => 'Pause scheduled task',
                'schedule_resume' => 'Resume scheduled task',
                'schedule_delete' => 'Delete scheduled task',
                _ => 'Read scheduled tasks',
              }
            : null) ??
        request.action ??
        repairAction(repair) ??
        switch (request.tool) {
          'env_exec' => 'Run command',
          'env_write_file' => 'Write file',
          'env_snapshot' => 'Save snapshot',
          'skill_write' => 'Save skill',
          'skill_delete' => 'Delete skill',
          'skill_install' => 'Install skill',
          'skill_read' => 'Read skill',
          'mcp_add' => 'Connect a service',
          'browser_click' => 'Click on the page',
          'browser_type' => 'Enter text on the page',
          'browser_press' => 'Send a keystroke',
          'browser_login' => 'Sign in',
          'env_read_file' => 'Read file',
          'env_list_dir' => 'List files',
          'env_list' => 'List workspaces',
          'env_status' => 'Check workspace status',
          _ => request.tool.replaceAll('_', ' '),
        };
    final impact = switch (repair) {
      'kill_processes' => 'This stops every process started by AGENT. Unfinished work may be lost.',
      'restart' => 'Running processes will stop. Files on disk are kept.',
      'rollback' => 'This restores the system from a snapshot and keeps /workspace.',
      'rebuild' => 'This removes installed packages and system changes. Only /workspace is kept.',
      _ => null,
    };
    final target = env == null ? title : '$title on $env';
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
      body = simpleRepair ? TRCollapsible(trigger: const Text('Request details'), content: preview) : preview;
    }
    return TRChatRequestCard(
      maxWidth: TRMeasurements.overlayWidthMd,
      icon: schedule ? LucideIcons.calendarClock : LucideIcons.shieldQuestionMark,
      intent: destructive ? TRIntent.danger : TRIntent.warning,
      title: pending ? '$target?' : target,
      description:
          impact ??
          switch (request.tool) {
            'env_write_file' => 'An existing file at this path will be overwritten.',
            'env_exec' when env != null => null,
            'skill_delete' => 'This removes a saved skill.',
            'browser_click' ||
            'browser_press' ||
            'browser_type' => 'This may submit information or change something on the site.',
            _ => request.action == null ? null : request.summary,
          },
      resolvedLabel: pending ? null : _resolved(state, approvals: true),
      resolvedIcon: state is RequestApproved ? LucideIcons.check : LucideIcons.ban,
      body: body,
      actions: [
        TRButton(
          appearance: TRAppearance.outline,
          onPressed: () => responder.deny(id),
          child: const Text('Deny'),
        ),
        TRButton(
          intent: destructive ? TRIntent.danger : TRIntent.primary,
          onPressed: () => responder.approve(id),
          child: Text(
            request.tool == 'schedule_create'
                ? 'Schedule'
                : request.rememberChat || request.rememberService
                ? 'Allow once'
                : 'Allow',
          ),
        ),
        if (request.rememberChat || request.rememberService)
          TRMenu.icon(
            icon: const Icon(LucideIcons.chevronDown),
            label: 'More approval options',
            menuChildren: [
              if (request.rememberChat)
                TRMenuItem(
                  onPressed: () => responder.approve(id, scope: ApprovalScope.chat),
                  child: const Text('Allow this action in this chat'),
                ),
              if (request.rememberService)
                TRMenuItem(
                  onPressed: () => responder.approve(id, scope: ApprovalScope.service),
                  child: const Text('Always allow this read on this service'),
                ),
            ],
          ),
      ],
    );
  }
}

String _resolved(RequestState state, {bool approvals = false}) => switch (state) {
  RequestApproved() => 'Allowed',
  RequestDenied() => 'Denied',
  RequestChosen() => 'Answered',
  RequestStored() => 'Saved to the vault',
  RequestConnected() => 'Connected',
  RequestAnswered() => 'Answered',
  RequestDismissed() => approvals ? 'Denied' : 'Skipped',
  RequestCancelled() => 'Cancelled',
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
      title: 'Verify your sign-in',
      icon: LucideIcons.shieldCheck,
      description: [
        r.purpose,
        '${r.origin} needs a one-time code to confirm it’s you.',
        if (r.retry) 'The site still asks for a code. Try a fresh one.',
      ].join('\n'),
      resolvedLabel: widget.state is RequestPending
          ? null
          : widget.state is RequestAnswered
          ? 'Code sent'
          : _resolved(widget.state),
      body: AutofillGroup(
        onDisposeAction: AutofillContextAction.cancel,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: TRSpacing.small,
          children: [
            TRText(switch (r.method) {
              'Authenticator app' =>
                'Open your authenticator app and enter the current code for this account, not the setup key.',
              'Text message' => 'Enter the latest code the site sent to your phone.',
              'Email' =>
                'Enter the latest code from the sign-in email. Check your spam folder if it’s missing.',
              _ => 'Check your authenticator app, text messages or email. Enter only the current code, never a setup key.',
            }, variant: TRTextVariant.bodySm),
            TRTextField(
              label: 'One-time code',
              controller: _code,
              obscureText: true,
              maxLines: 1,
              focusNode: _focus,
              enabled: !_sent,
              autofillHints: const [AutofillHints.oneTimeCode],
              errorText: _invalid ? 'Enter 4–12 letters or digits.' : null,
              helperText: 'Used once. Not saved in chat or the vault.',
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
          child: const Text('Not now'),
        ),
        TRButton(
          intent: TRIntent.primary,
          loading: _sent,
          onPressed: _sent ? null : _submit,
          child: const Text('Verify'),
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
        setState(() => _error = '${f.label} is required.');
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
    final title = r.secretKind == 'login' ? 'Sign in to ${r.name}' : '${r.name} access';
    final purpose = r.purpose.trim();
    return TRChatRequestCard(
      icon: LucideIcons.keyRound,
      title: title,
      description: [
        if (purpose.isNotEmpty && purpose != title) purpose,
        if (r.signIn) ...[
          'The vault saves your sign-in for ${r.origin}. The AI can’t see your password.',
          'If the site asks for a code, you’ll enter it next.',
        ] else
          'Saved in the vault for ${r.origin}. The AI can use it but cannot read it.',
      ].join('\n'),
      resolvedLabel: pending ? null : _resolved(widget.state),
      resolvedIcon: widget.state is RequestStored ? LucideIcons.lockKeyhole : null,
      body: AutofillGroup(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: TRSpacing.medium,
          children: [
            for (final (i, f) in r.fields.indexed)
              TRTextField(
                label: f.optional ? '${f.label} (optional)' : f.label,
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
          child: const Text('Not now'),
        ),
        TRButton(
          intent: TRIntent.primary,
          loading: _sent,
          onPressed: _sent ? null : _submit,
          leading: const Icon(LucideIcons.lockKeyhole),
          child: Text(r.signIn ? 'Save & sign in' : 'Save to vault'),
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
          if (s.status != 'connected') throw ApiException(0, s.lastError ?? 'The token was not accepted.');
        default:
          final s = await api.refreshMcp(r.server);
          if (s.status != 'connected') throw ApiException(0, s.lastError ?? 'The service did not answer.');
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
      title: 'Connect ${r.title}',
      description: '${r.purpose}\n$host',
      resolvedLabel: pending ? null : _resolved(widget.state),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.medium,
        children: [
          if (r.auth == 'token')
            TRTextField(
              label: 'Access token',
              controller: _token,
              obscureText: true,
              maxLines: 1,
              helperText: 'Saved in the vault. The assistant can use it but never read it.',
              onSubmitted: (_) => _connect(),
            )
          else if (r.auth == 'oauth')
            const TRText(
              'Sign in opens in a new window. Manage the connection in Settings → MCP services.',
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
          child: const Text('Not now'),
        ),
        TRButton(
          intent: TRIntent.primary,
          loading: _busy,
          onPressed: _busy ? null : _connect,
          leading: Icon(r.auth == 'oauth' ? LucideIcons.externalLink : LucideIcons.plug),
          child: Text(r.auth == 'oauth' ? 'Sign in' : 'Connect'),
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
            return setState(() => _error = '${f.label} must be a number.');
          }
        case 'integer':
          v = text == null || text.isEmpty ? null : int.tryParse(text);
          if (text != null && text.isNotEmpty && v == null) {
            return setState(() => _error = '${f.label} must be a whole number.');
          }
        case 'string':
          v = text == null || text.isEmpty ? null : text;
        default:
          v = _values[f.name];
      }
      if (f.required && (v == null || (v is List && v.isEmpty))) {
        return setState(() => _error = '${f.label} is required.');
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
    final label = f.required ? f.label : '${f.label} (optional)';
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
          placeholder: 'Choose',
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
      title: '${r.server} asks',
      description: r.message,
      resolvedLabel: pending ? null : _resolved(widget.state),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.medium,
        children: [
          for (final f in r.fields) _field(f),
          const TRText(
            'Your answer goes to this service only. Do not enter passwords here.',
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
          child: const Text('Decline'),
        ),
        TRButton(
          intent: TRIntent.primary,
          loading: _sent,
          onPressed: _sent ? null : _submit,
          child: const Text('Send'),
        ),
      ],
    );
  }
}
