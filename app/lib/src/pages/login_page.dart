import '../l10n/localization.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../settings.dart';
import '../widgets.dart';

class LoginPage extends StatefulWidget {
  const LoginPage({
    required this.config,
    required this.status,
    required this.onSignedIn,
    this.onChangeServer,
    this.onDemo,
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
  final VoidCallback? onChangeServer, onDemo;
  final VoidCallback? onOidc, onCancel;
  final String? confirmation, oidcError;
  final bool signedOut;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  // `?password=...` pre-fills the password (local development only).
  late final _password = TextEditingController(
    text: widget.config.backend == null ? Uri.base.queryParameters['password'] ?? '' : '',
  );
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
  bool _busy = false;

  @override
  void dispose() {
    _password.dispose();
    _device.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy || _password.text.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final password = _password.text;
    try {
      final token = await CoreApi(widget.config).login(
        password: _password.text,
        deviceName: _device.text.trim().isEmpty ? defaultDeviceName(context.l10n) : _device.text.trim(),
      );
      if (mounted) widget.onSignedIn(token);
    } on ApiException catch (e) {
      if (mounted && password == _password.text) {
        setState(() => _error = e.unauthorized ? context.l10n.authWrongPassword : e.message);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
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
              child: Column(
                spacing: TRSpacing.medium,
                children: [
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      code,
                      textDirection: TextDirection.ltr,
                      style: TRTypography.resolve(context, TRTextVariant.display).copyWith(
                        fontFamily: TRTypography.code.fontFamily,
                        letterSpacing: TRSpacing.extraSmall,
                        color: context.tinyrackTheme.text,
                      ),
                    ),
                  ),
                  TRBadge(variant: TRStatusVariant.info, child: Text(context.l10n.statusWaiting)),
                ],
              ),
            ),
          ],
          actions: [TRButton(onPressed: widget.onCancel, child: Text(context.l10n.commonCancel))],
        ),
      );
    }
    return AuthScaffold(
      title: widget.signedOut ? context.l10n.authSignedOut : context.l10n.authSignInTitle(widget.status.name),
      description: CoreConfig.normalize(widget.config.baseUrl),
      fields: [
        if (widget.oidcError case final error?) ErrorAlert(error),
        if (widget.status.oidcName case final name?)
          TRButton(
            intent: TRIntent.primary,
            onPressed: _busy ? null : widget.onOidc,
            child: Text(
              widget.oidcError == null ? context.l10n.authContinueWith(name) : context.l10n.authOtherAccount,
            ),
          ),
        if (!widget.status.oidcOnly) ...[
          TRTextField(
            label: context.l10n.authPassword,
            controller: _password,
            onEditingComplete: _password.clearComposing,
            helperText: context.l10n.authPasswordHint,
            errorText: _error,
            onChanged: (_) => setState(() => _error = null),
            obscureText: true,
            autofocus: true,
            onSubmitted: (_) => _submit(),
          ),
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
        if (widget.onDemo != null)
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: _busy ? null : widget.onDemo,
            child: Text(context.l10n.demoStart),
          ),
        if (widget.onChangeServer != null)
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: _busy ? null : widget.onChangeServer,
            child: Text(context.l10n.authChangeServer),
          ),
        if (!widget.status.oidcOnly)
          TRButton(
            intent: TRIntent.primary,
            loading: _busy,
            onPressed: _busy || _password.text.isEmpty ? null : _submit,
            child: Text(context.l10n.authSignIn),
          ),
      ],
    );
  }
}
