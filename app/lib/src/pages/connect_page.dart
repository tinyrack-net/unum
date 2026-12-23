import '../command_lane.dart';
import '../action_roles.dart';
import '../l10n/localization.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../widgets.dart';

/// First screen of the native apps: where is your Unum server?
class ConnectPage extends StatefulWidget {
  const ConnectPage({required this.onConnect, this.onLocal, this.initialUrl, this.error, super.key});

  final Future<void> Function(String url, bool Function() current) onConnect;
  final Future<void> Function()? onLocal;
  final String? initialUrl;
  final String? error;

  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> with CommandLane {
  late final _url = TextEditingController(text: widget.initialUrl ?? '');

  late String? _error = widget.error;
  int _revision = 0;

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (commandBusy) return;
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
    await runCommand(() async {
      try {
        await widget.onConnect(url, current);
      } catch (_) {
        if (current()) setState(() => _error = context.l10n.authRetryAddress);
      }
    }, onStart: () => _error = null);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final local = widget.onLocal;
    final address = TRTextField(
      label: l.authAddress,
      placeholder: 'https://unum.example.com',
      controller: _url,
      keyboardType: TextInputType.url,
      autofocus: widget.onLocal == null,
      onChanged: (_) {
        _revision++;
        if (_error != null) setState(() => _error = null);
      },
      errorText: _error,
      onEditingComplete: _url.clearComposing,
      onSubmitted: (_) => _submit(),
    );
    final connect = TRButton(
      intent: AppAction.commit,
      loading: commandBusy,
      onPressed: commandBusy ? null : _submit,
      child: Text(local == null ? l.commonContinue : l.authConnect),
    );
    return AuthScaffold(
      title: l.authConnect,
      description: local == null ? l.authAddressHint : l.desktopChoice,
      fields: [
        if (local == null)
          address
        else ...[
          TRButton(
            intent: AppAction.commit,
            onPressed: commandBusy ? null : () => runCommand(local),
            child: Text(l.desktopStart),
          ),
          TRCollapsible(
            trigger: Text(l.connectExisting),
            defaultOpen: (widget.initialUrl?.trim().isNotEmpty ?? false) || widget.error != null,
            disabled: commandBusy,
            content: TRFlowColumn.fields(
              children: [
                address,
                TextFieldTapRegion(child: connect),
              ],
            ),
          ),
        ],
      ],
      actions: [if (local == null) connect],
    );
  }
}
