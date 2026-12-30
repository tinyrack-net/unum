import '../command_lane.dart';
import '../action_roles.dart';
import '../l10n/localization.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'package:lucide_flutter/lucide_flutter.dart';

import '../text_roles.dart';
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
  late bool _remote = widget.initialUrl?.trim().isNotEmpty ?? false;
  int _revision = 0;

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (commandBusy) return;
    final input = _url.text.trim();
    final url = input.contains('://') ? input : 'https://$input';
    final uri = Uri.tryParse(url);
    if (input.isEmpty ||
        uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.port < 1 ||
        uri.port > 65535 ||
        input.contains('\\') ||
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
    if (local != null && !_remote) {
      return AuthScaffold(
        title: l.desktopChoice,
        allowLanguageChange: true,
        fields: [
          if (widget.error case final message?) ErrorAlert(message),
          TRListCard(
            children: [
              TRNavigationRow(
                leading: const Icon(LucideIcons.monitor),
                label: AppText.paneTitle(l.desktopStart),
                description: AppText.support(l.onboardLocal),
                enabled: !commandBusy,
                onPressed: () => runCommand(local),
              ),
              TRNavigationRow(
                leading: const Icon(LucideIcons.link),
                label: AppText.paneTitle(l.connectExisting),
                description: AppText.support(l.onboardRemote),
                enabled: !commandBusy,
                onPressed: () {
                  if (commandBusy) return;
                  setState(() {
                    _remote = true;
                    _error = null;
                  });
                },
              ),
            ],
          ),
        ],
        actions: const [],
      );
    }
    void back() {
      if (commandBusy) return;
      setState(() {
        _remote = false;
        _revision++;
      });
    }

    final address = TRTextField(
      help: local == null
          ? TRDisclosureButton(label: Text(l.onboardHelp), content: AppText.detail(l.onboardHint))
          : null,
      label: l.authAddress,
      placeholder: 'https://unum.example.com',
      controller: _url,
      keyboardType: TextInputType.url,
      autofocus: true,
      onChanged: (_) {
        _revision++;
        setState(() => _error = null);
      },
      errorText: _error,
      onEditingComplete: _url.clearComposing,
      onSubmitted: (_) => _submit(),
    );
    final connect = TRButton(
      intent: AppAction.commit,
      loading: commandBusy,
      onPressed: commandBusy || _url.text.trim().isEmpty ? null : _submit,
      child: Text(l.authConnect),
    );
    return PopScope(
      canPop: local == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && local != null) back();
      },
      child: AuthScaffold(
        title: l.authConnect,
        description: l.authAddressHint,
        allowLanguageChange: local == null,
        fields: [address],
        actions: [
          if (local != null)
            TRButton(
              appearance: AppAction.cancel,
              onPressed: commandBusy ? null : back,
              child: Text(l.commonBack),
            ),
          connect,
        ],
      ),
    );
  }
}
