import '../l10n/localization.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../widgets.dart';

/// First screen of the native apps: where is your Unum server?
class ConnectPage extends StatefulWidget {
  const ConnectPage({
    required this.onConnect,
    this.onDemo,
    this.onLocal,
    this.initialUrl,
    this.error,
    super.key,
  });

  final Future<void> Function(String url, bool Function() current) onConnect;
  final VoidCallback? onDemo;
  final Future<void> Function()? onLocal;
  final String? initialUrl;
  final String? error;

  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> {
  late final _url = TextEditingController(text: widget.initialUrl ?? '');
  bool _busy = false;

  late String? _error = widget.error;
  int _revision = 0;

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final url = _url.text.trim();
    final uri = Uri.tryParse(CoreConfig.normalize(url));
    if (url.isEmpty ||
        uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        RegExp(r'\s').hasMatch(url)) {
      setState(() => _error = context.l10n.authInvalidAddress);
      return;
    }
    final revision = _revision;
    bool current() => mounted && revision == _revision;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.onConnect(url, current);
    } catch (_) {
      if (current()) setState(() => _error = context.l10n.authRetryAddress);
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
          autofocus: widget.onLocal == null && widget.onDemo == null,
          onChanged: (_) {
            _revision++;
            if (_error != null) setState(() => _error = null);
          },
          errorText: _error,
          onEditingComplete: _url.clearComposing,
          onSubmitted: (_) => _submit(),
        ),
      ],
      actions: [
        if (widget.onDemo != null)
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: _busy ? null : widget.onDemo,
            child: Text(context.l10n.demoStart),
          ),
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
