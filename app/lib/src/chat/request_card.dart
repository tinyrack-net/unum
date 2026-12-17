import 'dart:convert';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../mcp_connect.dart';

import 'package:url_launcher/url_launcher.dart';

import 'chat_markdown.dart';

/// Answers to a request, sent on the chat socket.
abstract interface class RequestResponder {
  /// For actions that call the REST API first (connecting an MCP server).
  CoreApi get api;
  void approve(String request);
  void connected(String request);
  void submitForm(String request, Map<String, Object?> values);
  void linkDone(String request);
  void deny(String request);
  void choose(String request, int option);
  void dismiss(String request);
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
      final ApprovalRequest r => TRChatRequestCard(
        icon: LucideIcons.shieldQuestionMark,
        intent: TRIntent.warning,
        title: 'Allow ${_toolLabel(r.tool)}?',
        description: r.summary,
        resolvedLabel: pending ? null : _resolved(state, approvals: true),
        body: CodeBlock(
          text: const JsonEncoder.withIndent('  ').convert(r.arguments),
          language: 'json',
          maxLines: 12,
        ),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => responder.deny(id),
            child: const Text('Deny'),
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: () => responder.approve(id),
            child: const Text('Allow'),
          ),
        ],
      ),
      final ChoiceRequest r => TRChatRequestCard(
        icon: LucideIcons.messageCircleQuestionMark,
        title: r.question,
        resolvedLabel: pending
            ? null
            : switch (state) {
                RequestChosen(:final option) when option < r.options.length => r.options[option],
                _ => _resolved(state),
              },
        body: Wrap(
          spacing: TRSpacing.small,
          runSpacing: TRSpacing.small,
          children: [
            for (final (i, o) in r.options.indexed)
              TRButton(
                appearance: TRAppearance.outline,
                onPressed: () => responder.choose(id, i),
                child: Text(o),
              ),
          ],
        ),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => responder.dismiss(id),
            child: const Text('Skip'),
          ),
        ],
      ),
      final CredentialRequest r => _CredentialCard(id: id, request: r, state: state, responder: responder),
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

String _toolLabel(String tool) => switch (tool) {
  'env_exec' => 'running a command',
  'env_write_file' => 'writing a file',
  'env_repair' => 'repairing an environment',
  'env_snapshot' => 'saving a snapshot',
  _ => tool,
};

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

/// Credential form. Values live only in this widget's controllers until they
/// are sent; they are cleared right after and never stored in the app.
class _CredentialCard extends StatefulWidget {
  const _CredentialCard({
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
  late final Map<String, TextEditingController> _fields = {
    for (final f in widget.request.fields) f.name: TextEditingController(),
  };
  String? _error;
  bool _sent = false;

  @override
  void dispose() {
    for (final c in _fields.values) {
      c.clear();
      c.dispose();
    }
    super.dispose();
  }

  void _submit() {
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
    final host = Uri.tryParse(r.origin)?.host ?? r.origin;
    return TRChatRequestCard(
      icon: LucideIcons.keyRound,
      title: r.secretKind == 'login' ? 'Sign in to ${r.name}' : '${r.name} access',
      description: '${r.purpose}\nSaved in the vault for $host. The assistant can use it but never read it.',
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
                autofocus: i == 0,
                autofillHints: switch (f.name) {
                  'username' || 'email' => const [AutofillHints.username],
                  'password' => const [AutofillHints.password],
                  'totp' => const [AutofillHints.oneTimeCode],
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
          child: const Text('Save to vault'),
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
              'Sign in opens in a new window. The account stays connected in Settings → MCP.',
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
