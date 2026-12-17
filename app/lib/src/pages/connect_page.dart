import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';

class ConnectPage extends StatefulWidget {
  const ConnectPage({required this.onConnect, super.key});

  final ValueChanged<CoreConfig> onConnect;

  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> {
  final _url = TextEditingController(text: 'http://127.0.0.1:7000');
  final _token = TextEditingController();
  String? _error;
  bool _busy = false;

  Future<void> _submit() async {
    final config = CoreConfig(
      baseUrl: _url.text.trim(),
      token: _token.text.trim(),
    );
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await EnvApi(config).list();
      widget.onConnect(config);
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: TRCard(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const TRCardHeader(
                    children: [
                      TRCardTitle(child: Text('Connect to AGENT')),
                      TRCardDescription(
                        child: Text('Enter the core URL and access token.'),
                      ),
                    ],
                  ),
                  TRCardContent(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 12,
                      children: [
                        TRTextField(label: 'Core URL', controller: _url),
                        TRTextField(
                          label: 'Token',
                          controller: _token,
                          obscureText: true,
                          onSubmitted: (_) => _submit(),
                        ),
                        if (_error != null)
                          TRAlert(
                            variant: TRStatusVariant.danger,
                            title: const Text('Could not connect'),
                            description: Text(_error!),
                          ),
                      ],
                    ),
                  ),
                  TRCardFooter(
                    children: [
                      TRButton(
                        intent: TRIntent.primary,
                        loading: _busy,
                        onPressed: _busy ? null : _submit,
                        child: const Text('Connect'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
