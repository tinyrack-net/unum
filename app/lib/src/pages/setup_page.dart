import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../settings.dart';
import '../widgets.dart';
import '../chat/chat_markdown.dart';
import 'llm_fields.dart';

class _Summary extends StatelessWidget {
  const _Summary({required this.rows});

  final List<(String, String)> rows;

  @override
  Widget build(BuildContext context) {
    return TRCard(
      padding: TRCardPadding.md,
      child: Column(
        spacing: TRSpacing.small,
        children: [
          for (final (k, v) in rows)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: TRSpacing.medium,
              children: [
                SizedBox(
                  width: 64,
                  child: TRText(k, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
                ),
                Expanded(child: TRText(v, variant: TRTextVariant.bodySm)),
              ],
            ),
        ],
      ),
    );
  }
}

/// First-run setup: setup code -> admin password -> LLM -> first sandbox.
class SetupPage extends StatefulWidget {
  const SetupPage({
    required this.config,
    required this.status,
    required this.onDone,
    this.onChangeServer,
    this.setupTicket,
    super.key,
  });

  final String? setupTicket;
  final CoreConfig config;
  final ServerStatus status;
  final ValueChanged<String> onDone;
  final VoidCallback? onChangeServer;

  @override
  State<SetupPage> createState() => _SetupPageState();
}

class _SetupPageState extends State<SetupPage> {
  int _step = 0;
  // `?setup_code=...` in the page URL pre-fills the code, so a link from the
  // operator opens setup ready to continue.
  late final _code = TextEditingController(text: Uri.base.queryParameters['setup_code'] ?? '');
  // `?password=...` pre-fills both password fields. Local development only:
  // the live preview link carries it so a fresh deploy is one click away.
  late final _password = TextEditingController(text: Uri.base.queryParameters['password'] ?? '');
  late final _confirm = TextEditingController(text: _password.text);
  late final _llm = LlmFieldsController(
    baseUrl: widget.status.llmDefaults.baseUrl,
    model: widget.status.llmDefaults.model,
    serverHasKey: widget.status.llmDefaults.hasKey,
  );
  bool _createSandbox = true;
  String? _error;
  bool _busy = false;

  late final CoreApi _api = CoreApi(widget.config, setupTicket: widget.setupTicket);

  static const _titles = ['Welcome to AGENT', 'Create a password', 'Choose a model', 'Review setup'];

  void _clearError(String _) {
    if (_error != null) setState(() => _error = null);
  }

  @override
  void dispose() {
    _code.dispose();
    _password.dispose();
    _confirm.dispose();
    _llm.dispose();
    super.dispose();
  }

  Future<void> _next() async {
    if (_busy || _llm.loading) return;
    setState(() => _error = null);
    switch (_step) {
      case 0:
        if (_code.text.trim().isEmpty) {
          setState(() => _error = 'Enter your setup code.');
          return;
        }
        // Validate the code by asking the server for models.
        setState(() => _busy = true);
        try {
          await _llm.loadModels(_api, setupCode: _code.text);
        } on ApiException catch (e) {
          if (!mounted) return;
          if (e.status != 502 && e.status != 504) {
            setState(() {
              _busy = false;
              _error = e.status == 403 ? 'Incorrect setup code.' : e.message;
            });
            return;
          }
          // Wrong LLM settings are fixed on the model step.
        }
        if (!mounted) return;
        setState(() {
          _busy = false;
          _step = widget.status.oidcOnly ? 2 : 1;
        });
      case 1:
        if (_password.text.length < 8) {
          setState(() => _error = 'Use 8 or more characters.');
          return;
        }
        if (_password.text != _confirm.text) {
          setState(() => _error = 'Passwords don’t match.');
          return;
        }
        setState(() => _step = 2);
      case 2:
        if (_llm.baseUrl.text.trim().isEmpty) {
          setState(() => _error = 'Enter the API base URL.');
          return;
        }
        if (_llm.model.text.trim().isEmpty) {
          setState(() => _error = 'Choose a model.');
          return;
        }
        try {
          _llm.provider;
        } on ApiException catch (e) {
          setState(() => _error = e.message);
          return;
        }
        setState(() => _step = 3);
      case 3:
        await _finish();
    }
  }

  Future<void> _finish() async {
    setState(() => _busy = true);
    try {
      final token = await _api.setup(
        setupCode: _code.text,
        password: widget.status.oidcOnly ? '' : _password.text,
        baseUrl: _llm.baseUrl.text.trim(),
        apiKey: _llm.apiKeyOrNull,
        model: _llm.model.text.trim(),
        deviceName: defaultDeviceName(context.l10n),
        createSandbox: _createSandbox,
        provider: _llm.provider,
      );
      if (mounted) widget.onDone(token);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AuthScaffold(
      maxWidth: 720,
      step: widget.status.oidcOnly ? (_step == 0 ? 0 : _step - 1, 3) : (_step, _titles.length),
      title: _titles[_step],
      description: _descriptions[_step],
      fields: [..._body(), if (_step >= 2 && _error != null) ErrorAlert(_error!)],
      actions: [
        if (_step == 0 && widget.onChangeServer != null)
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: _busy ? null : widget.onChangeServer,
            child: const Text('Change server'),
          ),
        if (_step > 0)
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: _busy
                ? null
                : () => setState(() {
                    _error = null;
                    _step -= widget.status.oidcOnly && _step == 2 ? 2 : 1;
                  }),
            child: const Text('Back'),
          ),
        ListenableBuilder(
          listenable: _llm,
          builder: (context, _) => TRButton(
            intent: TRIntent.primary,
            loading: _busy,
            onPressed: _busy || _llm.loading ? null : _next,
            child: Text(_step == _titles.length - 1 ? 'Finish setup' : 'Continue'),
          ),
        ),
      ],
    );
  }

  static const _descriptions = [
    'Enter the setup code to claim this server.',
    'Use this password to sign in on all your devices.',
    'Choose a provider, then enter a model ID or refresh the model list.',
    'Check your model and decide whether to create a sandbox.',
  ];

  List<Widget> _body() => switch (_step) {
    0 => [
      TRTextField(
        key: const ValueKey('setup-code'),
        label: 'Setup code',
        helperText: 'See the server logs.',
        errorText: _error,
        readOnly: _busy,
        onChanged: _clearError,
        placeholder: 'ABCD-EFGH',
        controller: _code,
        autofocus: true,
        onSubmitted: (_) => _next(),
      ),
      const TRCollapsible(
        trigger: Text('How do I find the code?'),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: TRSpacing.small,
          children: [
            TRText(
              'Run this in your Docker Compose folder and look for “setup code”.',
              variant: TRTextVariant.bodySm,
            ),
            CodeBlock(text: 'docker compose logs core', language: 'bash'),
          ],
        ),
      ),
    ],
    1 => [
      TRTextField(
        label: 'Password',
        helperText: 'At least 8 characters.',
        errorText: _password.text.length < 8 ? _error : null,
        onChanged: _clearError,
        textInputAction: TextInputAction.next,
        controller: _password,
        obscureText: true,
        autofocus: true,
      ),
      TRTextField(
        label: 'Confirm password',
        controller: _confirm,
        helperText: 'Repeat your password.',
        errorText: _password.text.length >= 8 ? _error : null,
        onChanged: _clearError,
        obscureText: true,
        onSubmitted: (_) => _next(),
      ),
    ],
    2 => [
      if (widget.status.llmDefaults.presets.isNotEmpty)
        TRSelect<String>.controlled(
          label: 'Provider',
          width: double.infinity,
          value: _llm.preset?.id ?? 'server',
          items: [
            const TRSelectItem(value: 'server', label: 'Server defaults'),
            for (final p in widget.status.llmDefaults.presets) TRSelectItem(value: p.id, label: p.name),
          ],
          onValueChange: (id) {
            if (id == null || id == (_llm.preset?.id ?? 'server')) return;
            setState(() {
              _error = null;
              _llm.select(
                widget.status.llmDefaults.presets.where((p) => p.id == id).firstOrNull,
                widget.status.llmDefaults,
              );
            });
          },
        ),
      if (_llm.preset?.id == 'opencode-go')
        const TRText(
          'Use a Chat Completions model. AGENT supplies the session header.',
          variant: TRTextVariant.bodySm,
          color: TRTextColor.muted,
        ),
      LlmFields(controller: _llm, api: _api, setupCode: _code.text),
    ],
    _ => [
      _Summary(
        rows: [
          ('Provider', _llm.preset?.name ?? 'Server defaults'),
          ('Model', _llm.model.text),
          ('API', _llm.baseUrl.text),
        ],
      ),
      TRCard(
        padding: TRCardPadding.md,
        child: Row(
          spacing: TRSpacing.medium,
          children: [
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: TRSpacing.extraSmall,
                children: [
                  TRText('Create a sandbox', weight: TRTextWeight.medium),
                  TRText(
                    'Run code in an isolated environment named sandbox-1. You can add one later in Settings.',
                    variant: TRTextVariant.bodySm,
                    color: TRTextColor.muted,
                  ),
                ],
              ),
            ),
            TRSwitch(
              checked: _createSandbox,
              disabled: _busy,
              onCheckedChange: (v) => setState(() => _createSandbox = v),
              semanticLabel: 'Create a sandbox',
            ),
          ],
        ),
      ),
    ],
  };
}
