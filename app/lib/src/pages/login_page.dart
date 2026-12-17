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
    super.key,
  });

  final CoreConfig config;
  final ServerStatus status;
  final ValueChanged<String> onSignedIn;
  final VoidCallback? onChangeServer;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  // `?password=...` pre-fills the password (local development only).
  final _password = TextEditingController(text: Uri.base.queryParameters['password'] ?? '');
  final _device = TextEditingController(text: defaultDeviceName());
  String? _error;
  bool _busy = false;

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final token = await CoreApi(widget.config).login(
        password: _password.text,
        deviceName: _device.text.trim().isEmpty ? defaultDeviceName() : _device.text.trim(),
      );
      widget.onSignedIn(token);
    } on ApiException catch (e) {
      setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AuthScaffold(
      title: 'Sign in to ${widget.status.name}',
      description: CoreConfig.normalize(widget.config.baseUrl),
      fields: [
        TRTextField(
          label: 'Password',
          controller: _password,
          obscureText: true,
          autofocus: true,
          onSubmitted: (_) => _submit(),
        ),
        TRTextField(
          label: 'Device name',
          helperText: 'Shown in Settings → Devices so you can sign this device out later.',
          controller: _device,
        ),
        if (_error != null) ErrorAlert(_error!, title: 'Could not sign in'),
      ],
      actions: [
        if (widget.onChangeServer != null)
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: widget.onChangeServer,
            child: const Text('Change server'),
          ),
        TRButton(
          intent: TRIntent.primary,
          loading: _busy,
          onPressed: _busy ? null : _submit,
          child: const Text('Sign in'),
        ),
      ],
    );
  }
}
