import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import '../device/local_server.dart';
import '../session.dart';
import '../widgets.dart';

class LocalServerSettings extends StatefulWidget {
  const LocalServerSettings({required this.session, super.key});
  final AppSession session;
  @override
  State<LocalServerSettings> createState() => _LocalServerSettingsState();
}

class _LocalServerSettingsState extends State<LocalServerSettings> {
  late final server = widget.session.device.server!;
  late bool shared = server.shared;
  late final browser = TextEditingController(text: server.browser);
  @override
  void dispose() {
    browser.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final value = browser.text.trim();
    final valid = LocalServer.validBrowser(value);
    final changed = shared != server.shared || value != server.browser;
    return Section(
      title: l.desktopServer,
      description: server.url,
      footer: [
        TRButton(
          intent: TRIntent.primary,
          onPressed: valid && changed ? () => widget.session.configureServer(shared, value) : null,
          child: Text(l.desktopRestart),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.medium,
        children: [
          if (widget.session.error case final error?) ErrorAlert(error),
          Row(
            children: [
              Expanded(child: TRText(l.desktopShare)),
              TRSwitch(
                checked: shared,
                onCheckedChange: (v) => setState(() => shared = v),
                semanticLabel: l.desktopShare,
              ),
            ],
          ),
          TRText(l.desktopShareHint, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
          TRTextField(
            label: l.desktopBrowser,
            controller: browser,
            placeholder: 'http://127.0.0.1:9222',
            helperText: l.desktopBrowserHint,
            errorText: valid ? null : l.desktopInvalid,
            onChanged: (_) => setState(() {}),
          ),
          TRText(l.desktopRestartHint, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
        ],
      ),
    );
  }
}
