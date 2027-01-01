part of 'request_card.dart';

// Display only the destination, never URL credentials, paths or query data.
Uri? _webDestination(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !{'http', 'https'}.contains(uri.scheme) || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri;
}

// A TLS credential target is not a web link. Keep the scheme and port visible.
String? _credentialDestination(CredentialRequest request) {
  if (request.signIn && request.origins.length != 1) return null;
  final labels = <String>[];
  for (final origin in request.origins) {
    final label = _destinationLabel(request, origin);
    if (label == null) return null;
    labels.add(label);
  }
  return labels.join(' · ');
}

String? _destinationLabel(CredentialRequest request, String origin) {
  final web = _webDestination(origin);
  if (web != null) return _host(web.origin);
  if (request.signIn || !{'login', 'api_token'}.contains(request.secretKind)) return null;
  final match = RegExp(r'^tls://([a-z0-9.-]+):([1-9][0-9]{0,4})$').firstMatch(origin);
  if (match == null || int.parse(match[2]!) > 65535) return null;
  final host = match[1]!;
  if (RegExp(r'^(?:[0-9]+|0x[0-9a-f]*)$').hasMatch(host.split('.').last)) return null;
  if (host.length > 253 ||
      host
          .split('.')
          .any(
            (label) => label.isEmpty || label.length > 63 || label.startsWith('-') || label.endsWith('-'),
          )) {
    return null;
  }
  return origin;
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
      _focus.requestFocus();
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
    return AutofillGroup(
      onDisposeAction: AutofillContextAction.cancel,
      child: TRChatRequestCard(
        title: context.l10n.requestCodeTitle,
        icon: LucideIcons.shieldCheck,
        eyebrow: _host(r.origin),
        resolvedLabel: widget.state is RequestPending
            ? null
            : widget.state is RequestAnswered
            ? context.l10n.requestCodeSent
            : _resolved(context.l10n, widget.state),
        body: TRSettingsForm(
          children: [
            TRTextField(
              label: context.l10n.requestOneTimeCode,
              controller: _code,
              placeholder: context.l10n.requestCodePlaceholder,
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
        secondaryActions: [
          TRButton(
            appearance: AppAction.cancel,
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
            intent: AppAction.commit,
            loading: _sent,
            onPressed: _sent ? null : _submit,
            child: Text(context.l10n.requestVerify),
          ),
        ],
      ),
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
  late final _focus = {for (final f in widget.request.fields) f.name: FocusNode()};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.state is RequestPending) _focus.values.firstOrNull?.requestFocus();
    });
  }

  late final Map<String, TextEditingController> _fields = {
    for (final f in widget.request.fields) f.name: TextEditingController(),
  };
  final _missing = <String>{};
  bool _sent = false;

  @override
  void dispose() {
    for (final node in _focus.values) {
      node.dispose();
    }
    for (final c in _fields.values) {
      c.clear();
      c.dispose();
    }
    super.dispose();
  }

  void _submit() {
    if (_sent || widget.state is! RequestPending || _credentialDestination(widget.request) == null) return;
    _missing.clear();
    for (final f in widget.request.fields) {
      final text = _fields[f.name]!.text;
      // Passwords retain their exact whitespace, including leading spaces.
      if (!f.optional && (f.name == 'password' ? text.isEmpty : text.trim().isEmpty)) {
        _missing.add(f.name);
      }
    }
    if (_missing.isNotEmpty) {
      setState(() {});
      _focus[_missing.first]?.requestFocus();
      return;
    }
    final values = {
      for (final f in widget.request.fields)
        if (_fields[f.name]!.text.isNotEmpty) f.name: _fields[f.name]!.text,
    };
    widget.responder.submitCredential(widget.id, values);
    for (final c in _fields.values) {
      c.clear();
    }
    setState(() => _sent = true);
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    final pending = widget.state is RequestPending;
    final destination = _credentialDestination(r);
    final title = r.secretKind == 'login'
        ? context.l10n.requestSignInTitle(r.name.toString())
        : context.l10n.requestAccessTitle(r.name.toString());
    return AutofillGroup(
      child: TRChatRequestCard(
        icon: LucideIcons.keyRound,
        eyebrow: destination == ''
            ? context.l10n.settingsVault
            : destination ?? context.l10n.requestLinkInvalid,
        title: pending && r.signIn && r.origins.length == 1 && r.name == _host(r.origins.single)
            ? context.l10n.authSignIn
            : title,
        description: destination?.contains('tls://') == true
            ? context.l10n.requestVaultTlsNotice
            : context.l10n.requestVaultReassurance,
        resolvedLabel: pending ? null : _resolved(context.l10n, widget.state),
        resolvedIcon: widget.state is RequestStored ? LucideIcons.lockKeyhole : null,
        body: TRSettingsForm(
          children: [
            for (final (i, f) in r.fields.indexed)
              TRTextField(
                label: f.optional ? context.l10n.requestOptionalField(_fieldLabel(f)) : _fieldLabel(f),
                controller: _fields[f.name],
                placeholder: switch (f.name) {
                  'password' => context.l10n.requestPasswordPlaceholder,
                  'token' => context.l10n.requestTokenPlaceholder,
                  _ => context.l10n.factEnterHere,
                },
                obscureText: f.secret || f.name == 'password' || f.name == 'token',
                maxLines: 1,
                focusNode: _focus[f.name],
                autofillHints: switch (f.name) {
                  'username' || 'email' => const [AutofillHints.username],
                  'password' => const [AutofillHints.password],
                  _ => null,
                },
                enabled: !_sent,
                errorText: _missing.contains(f.name)
                    ? context.l10n.requestRequiredField(_fieldLabel(f))
                    : null,
                onChanged: (_) {
                  if (_missing.contains(f.name)) setState(() => _missing.remove(f.name));
                },
                textInputAction: i == r.fields.length - 1 ? TextInputAction.done : TextInputAction.next,
                onEditingComplete: i == r.fields.length - 1 ? _fields[f.name]?.clearComposing : null,
                onSubmitted: i == r.fields.length - 1 ? (_) => _submit() : null,
              ),
          ],
        ),
        secondaryActions: [
          TRButton(
            appearance: AppAction.cancel,
            onPressed: _sent ? null : () => widget.responder.dismiss(widget.id),
            child: Text(context.l10n.requestNotNow),
          ),
        ],
        actions: [
          TRButton(
            intent: AppAction.commit,
            loading: _sent,
            onPressed: _sent || destination == null ? null : _submit,
            leading: const Icon(LucideIcons.lockKeyhole),
            child: Text(r.signIn ? context.l10n.requestSaveSignIn : context.l10n.requestSaveToVault),
          ),
        ],
      ),
    );
  }
}

/// Connect a service the assistant added: sign in (OAuth) or enter a token.
/// The credential goes to the server's MCP API (and on to the vault); the
/// chat only learns that it is connected.
class _McpConnectCard extends StatefulWidget {
  _McpConnectCard({required this.id, required this.request, required this.state, required this.responder})
    : super(key: ValueKey(id));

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
  bool _missingToken = false;

  @override
  void dispose() {
    _token.clear();
    _token.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    if (_busy || widget.state is! RequestPending) return;
    final r = widget.request;
    if (r.auth == 'token' && _token.text.trim().isEmpty) {
      setState(() => _missingToken = true);
      return;
    }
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
          connected = s.connection == 'connected';
        default:
          final s = await api.refreshMcp(r.server);
          connected = s.connection == 'connected';
      }
    } on Exception {
      connected = false;
    }
    if (!mounted || widget.state is! RequestPending) return;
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
    final destination = _webDestination(r.url)?.origin ?? r.server;
    return TRChatRequestCard(
      icon: LucideIcons.plug,
      header: AppText.support(destination),
      title: context.l10n.requestConnectService(r.title.toString()),
      description: r.auth == 'oauth' || r.auth == 'token' ? context.l10n.requestVaultReassurance : null,
      resolvedLabel: pending ? null : _resolved(context.l10n, widget.state),
      body: r.auth == 'token'
          ? TRSettingsForm(
              children: [
                TRTextField(
                  label: context.l10n.requestAccessToken,
                  placeholder: context.l10n.requestTokenPlaceholder,
                  controller: _token,
                  obscureText: true,
                  maxLines: 1,
                  enabled: !_busy,
                  errorText: _missingToken
                      ? context.l10n.requestRequiredField(context.l10n.requestAccessToken)
                      : null,
                  onChanged: (_) {
                    if (_missingToken) setState(() => _missingToken = false);
                  },
                  onEditingComplete: _token.clearComposing,
                  onSubmitted: (_) => _connect(),
                ),
              ],
            )
          : null,
      secondaryActions: [
        TRButton(
          appearance: AppAction.cancel,
          onPressed: _busy ? null : () => widget.responder.dismiss(widget.id),
          child: Text(context.l10n.requestNotNow),
        ),
      ],
      actions: [
        TRButton(
          intent: AppAction.commit,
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
  _McpFormCard({required this.id, required this.request, required this.state, required this.responder})
    : super(key: ValueKey(id));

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
  final _errors = <String, String>{};
  bool _sent = false;

  @override
  void dispose() {
    for (final c in _text.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _submit() {
    if (_sent || widget.state is! RequestPending) return;
    final out = <String, Object?>{};
    _errors.clear();
    for (final f in widget.request.fields) {
      Object? v;
      final text = _text[f.name]?.text.trim();
      switch (f.kind) {
        case 'number':
          final number = text == null || text.isEmpty ? null : num.tryParse(text);
          v = number;
          if (text != null && text.isNotEmpty && (number == null || !number.isFinite)) {
            _errors[f.name] = context.l10n.requestNumberRequired(f.label);
            continue;
          }
        case 'integer':
          v = text == null || text.isEmpty ? null : int.tryParse(text);
          if (text != null && text.isNotEmpty && v == null) {
            _errors[f.name] = context.l10n.requestIntegerRequired(f.label);
            continue;
          }
        case 'string':
          v = text == null || text.isEmpty ? null : text;
        default:
          v = _values[f.name];
      }
      if (f.required && (v == null || (v is List && v.isEmpty))) {
        _errors[f.name] = context.l10n.requestRequiredField(f.label);
        continue;
      }
      if (v != null) out[f.name] = v;
    }
    if (_errors.isNotEmpty) {
      setState(() {});
      return;
    }
    widget.responder.submitForm(widget.id, out);
    setState(() => _sent = true);
  }

  Widget _field(FormFieldSpec f) {
    final label = f.required ? f.label : context.l10n.requestOptionalField(f.label.toString());
    final error = _errors[f.name];
    switch (f.kind) {
      case 'boolean':
        return TRNavigationRow.toggle(
          label: Text(label),
          description: f.description == null ? null : Text(f.description!),
          checked: _values[f.name] == true,
          onChanged: _sent ? null : (v) => setState(() => _values[f.name] = v),
        );
      case 'choice':
        return TRSelect<String>.controlled(
          presentation: TRSelectPresentation.adaptive(context),
          label: label,
          width: double.infinity,
          value: _values[f.name] as String?,
          placeholder: context.l10n.requestChoose,
          enabled: !_sent,
          helperText: f.description,
          errorText: error,
          items: [for (final (v, l) in f.options) TRSelectItem(value: v, label: l)],
          onValueChange: (v) => setState(() {
            _values[f.name] = v;
            _errors.remove(f.name);
          }),
        );
      case 'multi_choice':
        final selected = ((_values[f.name] as List?) ?? const []).cast<String>().toSet();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: AppGap.of(context).heading,
          children: [
            AppText.label(label),
            if (f.description case final help?) AppText.support(help),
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
                setState(() {
                  _values[f.name] = (selected.contains(v) ? ({...selected}..remove(v)) : {...selected, v})
                      .toList();
                  _errors.remove(f.name);
                });
              },
            ),
            if (error != null) AppText.error(error),
          ],
        );
      default:
        return TRTextField(
          label: label,
          controller: _text[f.name],
          placeholder: context.l10n.factEnterHere,
          enabled: !_sent,
          errorText: error,
          onChanged: (_) {
            if (_errors.containsKey(f.name)) setState(() => _errors.remove(f.name));
          },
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
      header: AppText.support(context.l10n.requestServiceQuestion(r.server)),
      title: r.message,
      resolvedLabel: pending ? null : _resolved(context.l10n, widget.state),
      description: context.l10n.requestYourAnswerGoesToThisServiceOnly,
      body: TRSettingsForm(children: [for (final f in r.fields) _field(f)]),
      secondaryActions: [
        TRButton(
          appearance: AppAction.cancel,
          onPressed: _sent ? null : () => widget.responder.dismiss(widget.id),
          child: Text(context.l10n.requestDecline),
        ),
      ],
      actions: [
        TRButton(
          intent: AppAction.commit,
          loading: _sent,
          onPressed: _sent ? null : _submit,
          child: Text(context.l10n.requestSend),
        ),
      ],
    );
  }
}
