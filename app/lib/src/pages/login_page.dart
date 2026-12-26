import '../command_lane.dart';
import '../action_roles.dart';
import '../l10n/localization.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../settings.dart';
import '../text_roles.dart';
import '../widgets.dart';

class LoginPage extends StatefulWidget {
  const LoginPage({
    required this.config,
    required this.status,
    required this.onSignedIn,
    this.onChangeServer,
    this.onOidc,
    this.onCancel,
    this.confirmation,
    this.oidcError,
    this.signedOut = false,
    super.key,
  });

  final CoreConfig config;
  final ServerStatus status;
  final ValueChanged<String> onSignedIn;
  final VoidCallback? onChangeServer;
  final VoidCallback? onOidc, onCancel;
  final String? confirmation, oidcError;
  final bool signedOut;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> with CommandLane {
  // `?password=...` pre-fills the password (local development only).
  late final _password = TextEditingController(
    text: widget.config.backend == null ? Uri.base.queryParameters['password'] ?? '' : '',
  );
  // Preserve local preview links for the server's bootstrap account only.
  late final _email = TextEditingController(text: _password.text.isEmpty ? '' : 'admin@localhost.invalid');
  final _code = TextEditingController();
  bool _reset = false;
  bool _changed = false;
  final _device = TextEditingController();
  String _previousDefault = '';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = defaultDeviceName(context.l10n);
    if (_device.text == _previousDefault) _device.text = next;
    _previousDefault = next;
  }

  String? _error;

  @override
  void dispose() {
    _email.dispose();
    _code.dispose();
    _password.dispose();
    _device.dispose();
    super.dispose();
  }

  void _switchMode(bool reset, {bool changed = false}) => setState(() {
    _reset = reset;
    _error = null;
    _changed = changed;
    _password.clear();
    _code.clear();
  });
  bool get _ready =>
      !commandBusy &&
      _email.text.trim().isNotEmpty &&
      _password.text.isNotEmpty &&
      (!_reset || _code.text.trim().isNotEmpty);
  void _edited(String _) => setState(() {
    _error = null;
    _changed = false;
  });

  Future<void> _submit() async {
    if (!_ready) return;
    final email = _email.text.trim();
    if (_reset && _password.text.runes.length < 8) {
      setState(() => _error = context.l10n.setupShort);
      return;
    }
    await runCommand(() async {
      final password = _password.text;
      try {
        final api = CoreApi(widget.config);
        if (_reset) {
          await api.resetPassword(email: email, code: _code.text.trim(), password: password);
          if (mounted) _switchMode(false, changed: true);
          return;
        }
        final token = await api.login(
          email: email,
          password: _password.text,
          deviceName: _device.text.trim().isEmpty ? defaultDeviceName(context.l10n) : _device.text.trim(),
        );
        if (mounted) widget.onSignedIn(token);
      } on ApiException catch (e) {
        if (mounted && password == _password.text && email == _email.text.trim()) {
          setState(() => _error = !_reset && e.unauthorized ? context.l10n.authWrongPassword : e.message);
        }
      }
    }, onStart: () => _error = null);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.confirmation case final code?) {
      return PopScope<void>(
        canPop: widget.onCancel == null,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) widget.onCancel?.call();
        },
        child: AuthScaffold(
          title: context.l10n.authCheckBrowser,
          description: context.l10n.authMatchCode,
          fields: [
            TRCard(
              padding: TRCardPadding.lg,
              child: TRFlowColumn.group(
                mainAxisSize: MainAxisSize.max,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(code, textDirection: TextDirection.ltr, style: AppText.loginCode(context)),
                  ),
                  TRBadge(variant: TRStatusVariant.info, child: Text(context.l10n.statusWaiting)),
                ],
              ),
            ),
          ],
          actions: [
            TRButton(
              appearance: AppAction.cancel,
              onPressed: widget.onCancel,
              child: Text(context.l10n.commonCancel),
            ),
          ],
        ),
      );
    }
    return AuthScaffold(
      title: _reset
          ? context.l10n.authReset
          : widget.signedOut
          ? context.l10n.authSignedOut
          : context.l10n.authSignInTitle(widget.status.name),
      description: _reset ? context.l10n.authResetHint : CoreConfig.normalize(widget.config.baseUrl),
      fields: [
        if (!_reset) ...[
          if (widget.oidcError case final error?) ErrorAlert(error),
          if (widget.status.oidcName case final name?)
            TRButton(
              intent: AppAction.commit,
              onPressed: commandBusy ? null : widget.onOidc,
              child: Text(
                widget.oidcError == null
                    ? context.l10n.authContinueWith(name)
                    : context.l10n.authOtherAccount,
              ),
            ),
        ],
        if (!widget.status.oidcOnly && !widget.status.oidcSetup) ...[
          if (_changed) TRText(context.l10n.settingsPasswordChanged),
          TRTextField(
            label: context.l10n.authEmail,
            controller: _email,
            keyboardType: TextInputType.emailAddress,
            autofocus: true,
            textInputAction: TextInputAction.next,
            onChanged: _edited,
          ),
          if (_reset)
            TRTextField(
              label: context.l10n.authResetCode,
              controller: _code,
              onChanged: _edited,
              textInputAction: TextInputAction.next,
              obscureText: true,
            ),
          TRTextField(
            label: _reset ? context.l10n.settingsNewPassword : context.l10n.authPassword,
            controller: _password,
            onEditingComplete: _password.clearComposing,
            helperText: _reset ? context.l10n.setupLength : null,
            reserveErrorSpace: true,
            errorText: _error,
            onChanged: _edited,
            obscureText: true,
            onSubmitted: (_) => _submit(),
          ),
          if (!_reset)
            TRTextField(
              label: context.l10n.authDevice,
              helperText: context.l10n.authDeviceHint,
              onEditingComplete: _device.clearComposing,
              onSubmitted: (_) => _submit(),
              controller: _device,
            ),
        ],
      ],
      actions: [
        if (!widget.status.oidcOnly && !widget.status.oidcSetup)
          TRButton(
            appearance: AppAction.auxiliary,
            onPressed: commandBusy ? null : () => _switchMode(!_reset),
            child: Text(_reset ? context.l10n.commonBack : context.l10n.authReset),
          ),
        if (!_reset && widget.onChangeServer != null)
          TRButton(
            appearance: AppAction.auxiliary,
            onPressed: commandBusy ? null : widget.onChangeServer,
            child: Text(context.l10n.authChangeServer),
          ),
        if (!widget.status.oidcOnly && !widget.status.oidcSetup)
          TRButton(
            intent: AppAction.commit,
            loading: commandBusy,
            onPressed: _ready ? _submit : null,
            child: Text(_reset ? context.l10n.authReset : context.l10n.authSignIn),
          ),
      ],
    );
  }
}
