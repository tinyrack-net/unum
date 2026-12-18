import 'package:agent_app/src/l10n/localization.dart';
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

  List<String> get _titles => [
    context.l10n.setupWelcome,
    context.l10n.setupPassword,
    context.l10n.modelChoose,
    context.l10n.setupReview,
  ];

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
          setState(() => _error = context.l10n.setupNoCode);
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
              _error = e.status == 403 ? context.l10n.setupBadCode : e.message;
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
          setState(() => _error = context.l10n.setupShort);
          return;
        }
        if (_password.text != _confirm.text) {
          setState(() => _error = context.l10n.setupMismatch);
          return;
        }
        setState(() => _step = 2);
      case 2:
        if (_llm.baseUrl.text.trim().isEmpty) {
          setState(() => _error = context.l10n.setupNoUrl);
          return;
        }
        if (_llm.model.text.trim().isEmpty) {
          setState(() => _error = context.l10n.setupNoModel);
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
            child: Text(context.l10n.authChangeServer),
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
            child: Text(context.l10n.commonBack),
          ),
        ListenableBuilder(
          listenable: _llm,
          builder: (context, _) => TRButton(
            intent: TRIntent.primary,
            loading: _busy,
            onPressed: _busy || _llm.loading ? null : _next,
            child: Text(_step == _titles.length - 1 ? context.l10n.setupFinish : context.l10n.commonContinue),
          ),
        ),
      ],
    );
  }

  List<String> get _descriptions => [
    context.l10n.setupWelcomeHint,
    context.l10n.setupPasswordHint,
    context.l10n.setupProviderHint,
    context.l10n.setupReviewHint,
  ];

  List<Widget> _body() => switch (_step) {
    0 => [
      TRTextField(
        key: const ValueKey('setup-code'),
        label: context.l10n.setupCode,
        helperText: context.l10n.setupLogs,
        errorText: _error,
        readOnly: _busy,
        onChanged: _clearError,
        placeholder: 'ABCD-EFGH',
        controller: _code,
        autofocus: true,
        onSubmitted: (_) => _next(),
      ),
      TRCollapsible(
        trigger: Text(context.l10n.setupFindCode),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: TRSpacing.small,
          children: [
            TRText(context.l10n.setupFindHint, variant: TRTextVariant.bodySm),
            CodeBlock(text: 'docker compose logs core', language: 'bash'),
          ],
        ),
      ),
    ],
    1 => [
      TRTextField(
        label: context.l10n.authPassword,
        helperText: context.l10n.setupLength,
        errorText: _password.text.length < 8 ? _error : null,
        onChanged: _clearError,
        textInputAction: TextInputAction.next,
        controller: _password,
        obscureText: true,
        autofocus: true,
      ),
      TRTextField(
        label: context.l10n.setupConfirm,
        controller: _confirm,
        helperText: context.l10n.setupRepeat,
        errorText: _password.text.length >= 8 ? _error : null,
        onChanged: _clearError,
        obscureText: true,
        onSubmitted: (_) => _next(),
      ),
    ],
    2 => [
      if (widget.status.llmDefaults.presets.isNotEmpty)
        TRSelect<String>.controlled(
          label: context.l10n.modelProvider,
          width: double.infinity,
          value: _llm.preset?.id ?? 'server',
          items: [
            TRSelectItem(value: 'server', label: context.l10n.setupDefaults),
            for (final p in widget.status.llmDefaults.presets)
              TRSelectItem(
                value: p.id,
                label: p.id == 'custom' ? context.l10n.settingsOpenAICompatibleProvider : p.name,
              ),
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
        TRText(context.l10n.providerSessionHeader, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
      LlmFields(controller: _llm, api: _api, setupCode: _code.text),
    ],
    _ => [
      _Summary(
        rows: [
          (
            context.l10n.modelProvider,
            _llm.preset?.id == 'custom'
                ? context.l10n.settingsOpenAICompatibleProvider
                : _llm.preset?.name ?? context.l10n.setupDefaults,
          ),
          (context.l10n.modelName, _llm.model.text),
          ('API', _llm.baseUrl.text),
        ],
      ),
      TRCard(
        padding: TRCardPadding.md,
        child: Row(
          spacing: TRSpacing.medium,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: TRSpacing.extraSmall,
                children: [
                  TRText(context.l10n.setupSandbox, weight: TRTextWeight.medium),
                  TRText(
                    context.l10n.setupSandboxHint,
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
              semanticLabel: context.l10n.setupSandbox,
            ),
          ],
        ),
      ),
    ],
  };
}
