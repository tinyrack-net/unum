import '../l10n/localization.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../widgets.dart';

/// First screen of the native apps: where is your Unum server?
class ConnectPage extends StatefulWidget {
  const ConnectPage({required this.onConnect, this.onLocal, this.initialUrl, this.error, super.key});

  final Future<void> Function(String url) onConnect;
  final Future<void> Function()? onLocal;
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
      title: context.l10n.authConnect,
      description: widget.onLocal == null ? context.l10n.authAddressHint : context.l10n.desktopChoice,
      fields: [
        if (widget.onLocal != null) ...[
          TRButton(
            intent: TRIntent.primary,
            onPressed: _busy ? null : widget.onLocal,
            child: Text(context.l10n.desktopStart),
          ),
          const TRSeparator(),
        ],
        TRTextField(
          label: context.l10n.authAddress,
          placeholder: 'https://unum.example.com',
          controller: _url,
          keyboardType: TextInputType.url,
          autofocus: widget.onLocal == null,
          onSubmitted: (_) => _submit(),
        ),
        if (widget.error != null) ErrorAlert(widget.error!, title: context.l10n.authConnectionFailed),
      ],
      actions: [
        TRButton(
          intent: TRIntent.primary,
          loading: _busy,
          onPressed: _busy ? null : _submit,
          child: Text(widget.onLocal == null ? context.l10n.commonContinue : context.l10n.authConnect),
        ),
      ],
    );
  }
}
