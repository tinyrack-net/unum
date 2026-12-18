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

class _LoginPageState extends State<LoginPage> {
  // `?password=...` pre-fills the password (local development only).
  final _password = TextEditingController(text: Uri.base.queryParameters['password'] ?? '');
  final _device = TextEditingController(text: defaultDeviceName());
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
    try {
      final token = await CoreApi(widget.config).login(
        password: _password.text,
        deviceName: _device.text.trim().isEmpty ? defaultDeviceName() : _device.text.trim(),
      );
      if (mounted) widget.onSignedIn(token);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.unauthorized ? 'Incorrect password.' : e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.confirmation case final code?) {
      return AuthScaffold(
        title: 'Check your browser',
        description: 'Approve sign-in only if the code matches.',
        fields: [Text(code)],
        actions: [TRButton(onPressed: widget.onCancel, child: const Text('Cancel'))],
      );
    }
    return AuthScaffold(
      title: widget.signedOut ? 'Signed out' : 'Sign in to ${widget.status.name}',
      description: CoreConfig.normalize(widget.config.baseUrl),
      fields: [
        if (widget.oidcError case final error?) ErrorAlert(error),
        if (widget.status.oidcName case final name?)
          TRButton(
            intent: TRIntent.primary,
            onPressed: _busy ? null : widget.onOidc,
            child: Text(widget.oidcError == null ? 'Continue with $name' : 'Use another account'),
          ),
        if (!widget.status.oidcOnly) ...[
          TRTextField(
            label: 'Password',
            controller: _password,
            readOnly: _busy,
            helperText: 'Use your setup password.',
            errorText: _error,
            onChanged: (_) => setState(() => _error = null),
            obscureText: true,
            autofocus: true,
            onSubmitted: (_) => _submit(),
          ),
          TRTextField(
            label: 'Device name',
            helperText: 'Shown in Settings → Signed-in devices.',
            readOnly: _busy,
            onSubmitted: (_) => _submit(),
            controller: _device,
          ),
        ],
      ],
      actions: [
        if (widget.onChangeServer != null)
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: _busy ? null : widget.onChangeServer,
            child: const Text('Change server'),
          ),
        if (!widget.status.oidcOnly)
          TRButton(
            intent: TRIntent.primary,
            loading: _busy,
            onPressed: _busy || _password.text.isEmpty ? null : _submit,
            child: const Text('Sign in'),
          ),
      ],
    );
  }
}
