import '../command_lane.dart';
import '../action_roles.dart';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../editor.dart';
import '../settings.dart';
import '../text_roles.dart';
import '../widgets.dart';
import '../chat/chat_markdown.dart';
import 'provider_flow.dart';

/// First-run setup: proof of ownership, local credentials only without OIDC, optional model and external services.
class SetupPage extends StatefulWidget {
  const SetupPage({
    required this.config,
    required this.status,
    required this.onDone,
    this.onChangeServer,
    this.setupTicket,
    this.localCode,
    super.key,
  });

  final String? setupTicket;
  final String? localCode;
  final CoreConfig config;
  final ServerStatus status;
  final ValueChanged<String> onDone;
  final VoidCallback? onChangeServer;

  @override
  State<SetupPage> createState() => _SetupPageState();
}

class _SetupPageState extends State<SetupPage> with CommandLane {
  bool get _oidc => widget.status.oidcSetup;
  late int _step = _steps.first;
  // Bind the disclosure and submission to the same advertised destination.
  late final _origin = widget.status.configured ? null : widget.status.setupConnectOrigin;
  late final _mobileSupported = widget.status.setupMobileSupported;
  bool _remote = true;
  late bool _mobile = _mobileSupported;
  late final _steps = [if (widget.localCode == null) 0, if (!_oidc) 1, 2, if (_origin != null) 3];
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
  // Preserve local preview links for the server's bootstrap account only.
  late final _email = TextEditingController(text: _password.text.isEmpty ? '' : 'admin@localhost.invalid');
  late final _confirm = TextEditingController(text: _password.text);
  late final _flow = ConnectionFlow(
    api: _api,
    needsModel: true,
    setupCode: () => _code.text,
    unauthorized: () async {},
    save: (draft, name, model) {
      if (_origin != null && !_confirming) return _showServices();
      return _submit((draftId: draft.id, name: name, defaultModel: model!));
    },
  );

  /// The model of the server environment. Without a key, the built-in default
  /// endpoint is not a configuration worth offering.
  String? get _serverModel {
    final defaults = widget.status.llmDefaults;
    final builtIn = defaults.presets.any((p) => p.id == 'openai' && p.baseUrl == defaults.baseUrl);
    return defaults.hasKey || (defaults.baseUrl.isNotEmpty && !builtIn) ? defaults.model : null;
  }

  String? _error;

  late final CoreApi _api = CoreApi(widget.config, setupTicket: widget.setupTicket);

  List<String> get _titles => [
    context.l10n.setupWelcome,
    context.l10n.setupPassword,
    context.l10n.setupModel,
    context.l10n.setupServices,
  ];

  void _clearError(String _) {
    if (_error != null) setState(() => _error = null);
  }

  @override
  void dispose() {
    _code.dispose();
    _email.dispose();
    _password.dispose();
    _confirm.dispose();
    _flow.dispose();
    super.dispose();
  }

  bool get _validEmail => RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(_email.text.trim());

  Future<void> _next() async {
    if (commandBusy) return;
    setState(() => _error = null);
    switch (_step) {
      case 0:
        if (_code.text.trim().isEmpty) {
          setState(() => _error = context.l10n.setupNoCode);
          return;
        }
        final code = _code.text;
        await runCommand(() async {
          try {
            await _api.checkSetup(code);
            if (mounted && code == _code.text) setState(() => _step = _steps[1]);
          } on ApiException catch (e) {
            if (mounted && code == _code.text) {
              setState(() => _error = e.status == 403 && !_oidc ? context.l10n.setupBadCode : e.message);
            }
          }
        });
      case 1:
        if (!_validEmail) {
          setState(() => _error = context.l10n.authInvalidEmail);
          return;
        }
        if (_password.text.runes.length < 8) {
          setState(() => _error = context.l10n.setupShort);
          return;
        }
        if (_password.text != _confirm.text) {
          setState(() => _error = context.l10n.setupMismatch);
          return;
        }
        setState(() => _step = 2);
    }
  }

  bool get _confirming => _step == 3 && commandBusy;

  Future<void> _showServices() async {
    if (_step == 2) setState(() => _step = 3);
  }

  Future<void> _submit([({String draftId, String? name, String defaultModel})? connection]) async {
    final origin = _origin;
    final token = await _api.setup(
      externalServices: origin == null ? null : (origin: origin, remote: _remote, mobile: _mobile),
      setupCode: _code.text,
      email: _oidc ? '' : _email.text.trim(),
      password: _oidc ? '' : _password.text,
      deviceName: defaultDeviceName(context.l10n),
      connection: connection,
    );
    if (mounted) widget.onDone(token);
  }

  Future<void> _finish() async {
    await runCommand(() async {
      // Reuse the verified draft and ConnectionFlow's field/expiry handling.
      if (_flow.stage == ConnectionStage.model) {
        await _flow.finish();
        if (mounted && _flow.issue != null) setState(() => _step = 2);
        return;
      }
      try {
        await _submit();
      } on ApiException catch (e) {
        if (mounted) setState(() => _error = e.message);
      }
    }, onStart: () => _error = null);
  }

  @override
  Widget build(BuildContext context) => _step == 2
      ? ListenableBuilder(listenable: _flow, builder: (context, _) => _page(context))
      : _page(context);

  Widget _page(BuildContext context) {
    final l = context.l10n;
    final connecting = _step == 2 && _flow.stage != ConnectionStage.pick;
    final busy = commandBusy || (_step == 2 && _flow.saving);
    final checking = _step == 2 && _flow.checking;
    return PopScope<void>(
      canPop: _step == _steps.first && !connecting && !busy && !checking,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: AuthScaffold(
        // Each step starts at the top with its own focus.
        key: ValueKey((_step, connecting ? (_flow.stage, _flow.form) : null)),
        allowLanguageChange: widget.onChangeServer == null && _step == _steps.first && !connecting,
        step: (_steps.indexOf(_step), _steps.length),
        title: connecting ? connectionTitle(l, _flow) : _titles[_step],
        description: connecting ? null : _descriptions[_step],
        fields: [..._body(), if (_step >= 2 && _error != null) ErrorAlert(_error!)],
        actions: [
          if (_step == _steps.first && !connecting && widget.onChangeServer != null)
            TRButton(
              appearance: AppAction.auxiliary,
              onPressed: busy ? null : widget.onChangeServer,
              child: Text(l.authChangeServer),
            ),
          if (_step != _steps.first || connecting)
            TRButton(
              appearance: AppAction.auxiliary,
              onPressed: busy ? null : _back,
              child: Text(checking ? l.commonCancel : l.commonBack),
            ),
          if (_step == 2 && !connecting)
            TRButton(
              appearance: AppAction.alternative,
              loading: commandBusy,
              onPressed: busy || checking ? null : (_origin == null ? _finish : _showServices),
              child: Text(l.setupLater),
            )
          else if (connecting)
            connectionAction(l, _flow, finish: _origin == null ? l.setupFinish : l.commonContinue)
          else
            TRButton(
              intent: AppAction.commit,
              loading: commandBusy,
              onPressed: commandBusy ? null : (_step == 3 ? _finish : _next),
              child: Text(_step == 3 ? l.setupFinish : l.commonContinue),
            ),
        ],
      ),
    );
  }

  Future<void> _back() async {
    if (commandBusy) return;
    if (_step == 2) {
      if (_flow.checking) return _flow.back();
      if (_flow.stage != ConnectionStage.pick) {
        if (!_flow.dirty || await confirmDiscard(context)) _flow.back();
        return;
      }
      _flow.changed();
    }
    if (_step == _steps.first) return;
    setState(() {
      _error = null;
      _step = _steps[_steps.indexOf(_step) - 1];
    });
  }

  List<String> get _descriptions => [
    context.l10n.setupWelcomeHint,
    context.l10n.setupPasswordHint,
    context.l10n.setupProviderHint,
    context.l10n.setupServicesHint,
  ];

  List<Widget> _body() => switch (_step) {
    0 => [
      TRTextField(
        key: const ValueKey('setup-code'),
        label: context.l10n.setupCode,
        errorText: _error,
        onEditingComplete: _code.clearComposing,
        onChanged: _clearError,
        placeholder: 'ABCD-EFGH',
        controller: _code,
        autofocus: true,
        onSubmitted: (_) => _next(),
        help: TRDisclosureButton(
          label: Text(context.l10n.setupFindCode),
          content: TRFlowColumn.related(
            mainAxisSize: MainAxisSize.max,
            children: [
              AppText.detail(context.l10n.setupFindHint),
              CodeBlock(text: 'docker compose logs core', language: 'bash'),
            ],
          ),
        ),
      ),
    ],
    1 => [
      TRTextField(
        label: context.l10n.authEmail,
        controller: _email,
        keyboardType: TextInputType.emailAddress,
        onChanged: _clearError,
        errorText: !_validEmail ? _error : null,
        autofocus: true,
        textInputAction: TextInputAction.next,
      ),
      TRTextField(
        label: context.l10n.authPassword,
        helperText: context.l10n.setupLength,
        errorText: _validEmail && _password.text.runes.length < 8 ? _error : null,
        onChanged: _clearError,
        textInputAction: TextInputAction.next,
        controller: _password,
        obscureText: true,
      ),
      TRTextField(
        label: context.l10n.setupConfirm,
        controller: _confirm,
        onEditingComplete: _confirm.clearComposing,
        errorText: _validEmail && _password.text.runes.length >= 8 ? _error : null,
        onChanged: _clearError,
        obscureText: true,
        onSubmitted: (_) => _next(),
      ),
    ],
    3 => _services(context.l10n),
    _ => [
      if (_flow.stage == ConnectionStage.pick)
        ConnectionPicker(flow: _flow, presets: widget.status.llmDefaults.presets, serverModel: _serverModel)
      else
        ConnectionStep(flow: _flow),
    ],
  };

  List<Widget> _services(AppLocalizations l) => [
    AppText.secondary(l.setupServicesServer(_origin!)),
    TRListCard(
      children: [
        TRNavigationRow.toggle(
          label: Text(l.connectAdminRemote),
          description: Text(l.setupRemoteHint),
          checked: _remote,
          onChanged: commandBusy ? null : (value) => setState(() => _remote = value),
        ),
        if (_mobileSupported)
          TRNavigationRow.toggle(
            label: Text(l.setupMobile),
            description: Text(l.setupMobileHint),
            checked: _mobile,
            onChanged: commandBusy ? null : (value) => setState(() => _mobile = value),
          ),
      ],
    ),
    TRDisclosureButton(
      label: Text(l.setupServicesDetails),
      content: TRFlowColumn.related(
        children: [
          AppText.detail(l.setupRemoteDetails),
          if (_mobileSupported) AppText.detail(l.setupMobileDetails),
        ],
      ),
    ),
  ];
}
