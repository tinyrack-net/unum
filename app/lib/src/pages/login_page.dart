import '../command_lane.dart';
import '../action_roles.dart';
import '../l10n/localization.dart';

import 'package:flutter/foundation.dart' show kIsWeb;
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

enum _Step { initial, password, reset }

class _LoginPageState extends State<LoginPage> with CommandLane {
  // `?password=...` pre-fills the password (local development only).
  late final _password = TextEditingController(
    text: widget.config.backend == null ? Uri.base.queryParameters['password'] ?? '' : '',
  );
  // Preserve local preview links for the server's bootstrap account only.
  late final _email = TextEditingController(text: _password.text.isEmpty ? '' : 'admin@localhost.invalid');
  final _code = TextEditingController();
  _Step _step = _Step.initial;
  bool get _reset => _step == _Step.reset;
  bool _changed = false;
  String? _error;

  @override
  void dispose() {
    _email.dispose();
    _code.dispose();
    _password.dispose();
    super.dispose();
  }

  void _switchMode(_Step step, {bool changed = false}) => setState(() {
    _step = step;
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
          if (mounted) _switchMode(_Step.password, changed: true);
          return;
        }
        final token = await api.login(
          email: email,
          password: password,
          deviceName: defaultDeviceName(context.l10n),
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
          allowLanguageChange: false,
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
    final status = widget.status;
    final mixed = status.configured && status.authMode == 'mixed';
    final credentials = status.authMode == 'password' || (mixed && _step != _Step.initial);
    final nested = credentials && (_reset || mixed);
    void back() => _switchMode(_reset ? _Step.password : _Step.initial);

    return PopScope<void>(
      canPop: !nested,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && nested && !commandBusy) back();
      },
      child: AuthScaffold(
        allowLanguageChange: kIsWeb && !nested,
        title: _reset
            ? context.l10n.authReset
            : widget.signedOut
            ? context.l10n.authSignedOut
            : context.l10n.authSignInTitle(widget.status.name),
        description: _reset ? context.l10n.authResetHint : CoreConfig.normalize(widget.config.baseUrl),
        fields: [
          if (widget.oidcError case final error? when !credentials || (!mixed && !_reset)) ErrorAlert(error),
          if (!credentials) ...[
            if (status.oidcName case final name?)
              TRButton(
                intent: AppAction.commit,
                onPressed: commandBusy ? null : widget.onOidc,
                child: Text(
                  widget.oidcError == null
                      ? context.l10n.authContinueWith(name)
                      : context.l10n.authOtherAccount,
                ),
              ),
            if (mixed)
              TRButton(
                appearance: AppAction.alternative,
                onPressed: () => _switchMode(_Step.password),
                child: Text(context.l10n.onboardPassword),
              ),
          ] else ...[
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
          ],
        ],
        actions: [
          if (nested)
            TRButton(
              appearance: AppAction.auxiliary,
              onPressed: commandBusy ? null : back,
              child: Text(context.l10n.commonBack),
            ),
          if (credentials && !_reset)
            TRButton(
              appearance: AppAction.auxiliary,
              onPressed: commandBusy ? null : () => _switchMode(_Step.reset),
              child: Text(context.l10n.authReset),
            ),
          if (!nested && widget.onChangeServer != null)
            TRButton(
              appearance: AppAction.auxiliary,
              onPressed: commandBusy ? null : widget.onChangeServer,
              child: Text(context.l10n.authChangeServer),
            ),
          if (credentials)
            TRButton(
              intent: AppAction.commit,
              loading: commandBusy,
              onPressed: _ready ? _submit : null,
              child: Text(_reset ? context.l10n.authReset : context.l10n.authSignIn),
            ),
        ],
      ),
    );
  }
}
