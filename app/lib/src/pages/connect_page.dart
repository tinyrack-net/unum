import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../widgets.dart';

/// First screen of the native apps: where is your AGENT server?
class ConnectPage extends StatefulWidget {
  const ConnectPage({required this.onConnect, this.initialUrl, this.error, super.key});

  final Future<void> Function(String url) onConnect;
  final String? initialUrl;
  final String? error;

  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> {
  late final _url = TextEditingController(text: widget.initialUrl ?? '');
  bool _busy = false;

  Future<void> _submit() async {
    if (_url.text.trim().isEmpty) return;
    setState(() => _busy = true);
    try {
      await widget.onConnect(_url.text);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AuthScaffold(
      title: 'Connect to your server',
      description: 'Enter the address of your AGENT server, the same address you open in a browser.',
      fields: [
        TRTextField(
          label: 'Server address',
          placeholder: 'https://agent.example.com',
          controller: _url,
          keyboardType: TextInputType.url,
          autofocus: true,
          onSubmitted: (_) => _submit(),
        ),
        if (widget.error != null) ErrorAlert(widget.error!, title: 'Could not connect'),
      ],
      actions: [
        TRButton(
          intent: TRIntent.primary,
          loading: _busy,
          onPressed: _busy ? null : _submit,
          child: const Text('Continue'),
        ),
      ],
    );
  }
}
