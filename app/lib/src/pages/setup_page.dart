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
    super.key,
  });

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

  late final CoreApi _api = CoreApi(widget.config);

  static const _titles = ['Welcome to AGENT', 'Create a password', 'Connect a language model', 'Ready to go'];

  @override
  void dispose() {
    _llm.dispose();
    super.dispose();
  }

  Future<void> _next() async {
    setState(() => _error = null);
    switch (_step) {
      case 0:
        if (_code.text.trim().isEmpty) {
          setState(() => _error = 'Enter the setup code from the server logs.');
          return;
        }
        // Validate the code by asking the server for models.
        setState(() => _busy = true);
        try {
          await _llm.loadModels(_api, setupCode: _code.text);
        } on ApiException catch (e) {
          if (e.status == 403) {
            setState(() {
              _busy = false;
              _error = e.message;
            });
            return;
          }
          // Wrong LLM settings are fixed on the model step.
        }
        setState(() {
          _busy = false;
          _step = 1;
        });
      case 1:
        if (_password.text.length < 8) {
          setState(() => _error = 'Use at least 8 characters.');
          return;
        }
        if (_password.text != _confirm.text) {
          setState(() => _error = 'The passwords do not match.');
          return;
        }
        setState(() => _step = 2);
      case 2:
        if (_llm.model.text.trim().isEmpty) {
          setState(() => _error = 'Choose a model.');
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
        password: _password.text,
        baseUrl: _llm.baseUrl.text.trim(),
        apiKey: _llm.apiKeyOrNull,
        model: _llm.model.text.trim(),
        deviceName: defaultDeviceName(),
        createSandbox: _createSandbox,
      );
      widget.onDone(token);
    } on ApiException catch (e) {
      setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AuthScaffold(
      maxWidth: 520,
      step: (_step, _titles.length),
      title: _titles[_step],
      description: _descriptions[_step],
      fields: [..._body(), if (_error != null) ErrorAlert(_error!)],
      actions: [
        if (_step == 0 && widget.onChangeServer != null)
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: widget.onChangeServer,
            child: const Text('Change server'),
          ),
        if (_step > 0)
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: _busy
                ? null
                : () => setState(() {
                    _error = null;
                    _step--;
                  }),
            child: const Text('Back'),
          ),
        TRButton(
          intent: TRIntent.primary,
          loading: _busy,
          onPressed: _busy ? null : _next,
          child: Text(_step == _titles.length - 1 ? 'Finish setup' : 'Continue'),
        ),
      ],
    );
  }

  static const _descriptions = [
    'This server is not set up yet. To prove you own it, enter the setup code printed in the server logs.',
    'This password protects the server. Every app and browser signs in with it.',
    'AGENT works with any OpenAI-compatible API: OpenAI, OpenRouter, Bifrost, vLLM, Ollama and more.',
    'Review and finish. You can change all of this later in Settings.',
  ];

  List<Widget> _body() => switch (_step) {
    0 => [
      const CodeBlock(text: 'docker compose logs core | grep "setup code"', language: 'bash'),
      TRTextField(
        label: 'Setup code',
        placeholder: 'ABCD-EFGH',
        controller: _code,
        autofocus: true,
        onSubmitted: (_) => _next(),
      ),
    ],
    1 => [
      TRTextField(
        label: 'Password',
        helperText: 'At least 8 characters.',
        controller: _password,
        obscureText: true,
        autofocus: true,
      ),
      TRTextField(
        label: 'Confirm password',
        controller: _confirm,
        obscureText: true,
        onSubmitted: (_) => _next(),
      ),
    ],
    2 => [LlmFields(controller: _llm, api: _api, setupCode: _code.text)],
    _ => [
      _Summary(rows: [('Model', _llm.model.text), ('API', _llm.baseUrl.text)]),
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
                  TRText('Create sandbox-1', weight: TRTextWeight.medium),
                  TRText(
                    'An isolated container where the agent can run code right away.',
                    variant: TRTextVariant.bodySm,
                    color: TRTextColor.muted,
                  ),
                ],
              ),
            ),
            TRSwitch(
              checked: _createSandbox,
              onCheckedChange: (v) => setState(() => _createSandbox = v),
              semanticLabel: 'Create sandbox-1',
            ),
          ],
        ),
      ),
    ],
  };
}
