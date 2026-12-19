import 'package:unum_app/src/l10n/localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../settings.dart';
import '../widgets.dart';
import '../chat/chat_markdown.dart';
import 'llm_fields.dart';

/// First-run setup: proof of ownership, password and optional model.
class SetupPage extends StatefulWidget {
  const SetupPage({
    required this.config,
    required this.status,
    required this.onDone,
    this.onChangeServer,
    this.onDemo,
    this.setupTicket,
    this.localCode,
    super.key,
  });

  final String? setupTicket;
  final String? localCode;
  final CoreConfig config;
  final ServerStatus status;
  final ValueChanged<String> onDone;
  final VoidCallback? onChangeServer, onDemo;

  @override
  State<SetupPage> createState() => _SetupPageState();
}

class _SetupPageState extends State<SetupPage> {
  late final int _first = widget.localCode == null ? 0 : 1;
  late int _step = _steps.first;
  late final _steps = [if (_first == 0) 0, if (!widget.status.oidcOnly) 1, 2];
  // `?setup_code=...` in the page URL pre-fills the code, so a link from the
  // operator opens setup ready to continue.
  late final _code = TextEditingController(
    text: widget.config.backend == null
        ? widget.localCode ?? Uri.base.queryParameters['setup_code'] ?? ''
        : '',
  );
  // `?password=...` pre-fills both password fields. Local development only:
  // the live preview link carries it so a fresh deploy is one click away.
  late final _password = TextEditingController(
    text: widget.config.backend == null ? Uri.base.queryParameters['password'] ?? '' : '',
  );
  late final _confirm = TextEditingController(text: _password.text);
  late final _llm = LlmFieldsController(
    baseUrl: widget.status.llmDefaults.baseUrl,
    model: widget.status.llmDefaults.model,
    serverHasKey: widget.status.llmDefaults.hasKey,
  );
  String? _error;
  bool _busy = false;

  late final CoreApi _api = CoreApi(widget.config, setupTicket: widget.setupTicket);

  List<String> get _titles => [
    context.l10n.setupWelcome,
    context.l10n.setupPassword,
    context.l10n.setupModel,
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
        final code = _code.text;
        setState(() => _busy = true);
        try {
          await _api.checkSetup(code);
          if (mounted && code == _code.text) setState(() => _step = _steps[1]);
        } on ApiException catch (e) {
          if (mounted && code == _code.text) {
            setState(() => _error = e.status == 403 ? context.l10n.setupBadCode : e.message);
          }
        } finally {
          if (mounted) setState(() => _busy = false);
        }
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
        await _finish();
    }
  }

  Future<void> _finish({bool skip = false}) async {
    if (_busy) return;
    _error = null;
    setState(() => _busy = true);
    try {
      final token = await _api.setup(
        setupCode: _code.text,
        password: widget.status.oidcOnly ? '' : _password.text,
        useServerKey: !skip && _llm.useServerKey,
        deviceName: defaultDeviceName(context.l10n),
        provider: skip ? null : _llm.provider,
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
    return PopScope<void>(
      canPop: _step == _steps.first && !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_busy && _step != _steps.first) _back();
      },
      child: AuthScaffold(
        step: (_steps.indexOf(_step), _steps.length),
        title: _titles[_step],
        description: _descriptions[_step],
        fields: [..._body(), if (_step >= 2 && _error != null) ErrorAlert(_error!)],
        actions: [
          if (widget.onDemo != null && _step == _steps.first)
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: _busy ? null : widget.onDemo,
              child: Text(context.l10n.demoStart),
            ),
          if (_step == _steps.first && widget.onChangeServer != null)
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: _busy ? null : widget.onChangeServer,
              child: Text(context.l10n.authChangeServer),
            ),
          if (_step != _steps.first)
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: _busy ? null : _back,
              child: Text(context.l10n.commonBack),
            ),
          if (_step == 2)
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: _busy ? null : () => _finish(skip: true),
              child: Text(context.l10n.setupLater),
            ),
          ListenableBuilder(
            listenable: _llm,
            builder: (context, _) => TRButton(
              intent: TRIntent.primary,
              loading: _busy,
              onPressed: _busy || _llm.loading ? null : _next,
              child: Text(
                _step == _titles.length - 1 ? context.l10n.setupFinish : context.l10n.commonContinue,
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _back() => setState(() {
    _error = null;
    _step = _steps[_steps.indexOf(_step) - 1];
  });

  List<String> get _descriptions => [
    context.l10n.setupWelcomeHint,
    context.l10n.setupPasswordHint,
    context.l10n.setupProviderHint,
  ];

  List<Widget> _body() => switch (_step) {
    0 => [
      TRTextField(
        key: const ValueKey('setup-code'),
        label: context.l10n.setupCode,
        helperText: context.l10n.setupLogs,
        errorText: _error,
        onEditingComplete: _code.clearComposing,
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
        onEditingComplete: _confirm.clearComposing,
        helperText: context.l10n.setupRepeat,
        errorText: _password.text.length >= 8 ? _error : null,
        onChanged: _clearError,
        obscureText: true,
        onSubmitted: (_) => _next(),
      ),
    ],
    _ => [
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
      LlmFields(controller: _llm, api: _api, setupCode: _code.text, onChanged: () => _clearError('')),
    ],
  };
}
