import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import '../device/local_server.dart';
import '../session.dart';
import '../editor.dart' show confirmDiscard;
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
  void initState() {
    super.initState();
    widget.session.confirmServerExit = _leave;
  }

  bool get changed => shared != server.shared || browser.text.trim() != server.browser;
  Future<bool> _leave() async => !changed || await confirmDiscard(context);
  @override
  void dispose() {
    if (widget.session.confirmServerExit == _leave) widget.session.confirmServerExit = null;
    browser.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final value = browser.text.trim();
    final valid = LocalServer.validBrowser(value);
    return Section(
      title: l.desktopServer,
      description: server.url,
      footer: [
        TRButton(
          intent: TRIntent.primary,
          onPressed: valid && changed
              ? () {
                  widget.session.confirmServerExit = null;
                  widget.session.configureServer(shared, value);
                }
              : null,
          child: Text(l.desktopRestart),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.medium,
        children: [
          if (widget.session.error case final error?) ErrorAlert(error),
          TRSettingsGroup(
            children: [
              TRNavigationRow.staticContent(
                label: Text(l.desktopShare),
                description: Text(l.desktopShareHint),
                trailing: TRSwitch(
                  checked: shared,
                  onCheckedChange: (v) => setState(() => shared = v),
                  semanticLabel: l.desktopShare,
                ),
              ),
            ],
          ),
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
