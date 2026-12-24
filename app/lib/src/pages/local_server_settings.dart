import '../action_roles.dart';

import 'package:material_ui/material_ui.dart';

import '../settings_framework.dart';

import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import '../device/local_server.dart';
import '../session.dart';

import '../text_roles.dart';
import '../widgets.dart';

class LocalServerSettings extends StatefulWidget {
  const LocalServerSettings({required this.session, super.key});
  final AppSession session;
  @override
  State<LocalServerSettings> createState() => _LocalServerSettingsState();
}

class _LocalServerSettingsState extends State<LocalServerSettings> with SettingsEditorController {
  late final server = widget.session.device.server!;
  late bool shared = server.shared;
  late BrowserBackend backend = server.backend;
  late final browser = TextEditingController(text: server.browser);
  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.server);
  }

  bool get external => backend == BrowserBackend.cdp;
  bool get changed =>
      shared != server.shared ||
      backend != server.backend ||
      (external && browser.text.trim() != server.browser);
  @override
  bool get saving => false;
  @override
  bool get dirty => changed;
  @override
  void dispose() {
    browser.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final value = browser.text.trim();
    final available = server.browserBundled;
    final missing = backend == BrowserBackend.embedded && !available;
    final valid = !missing && (!external || LocalServer.validBrowser(value));
    return Section(
      title: l.desktopServer,
      footer: [
        TRButton(
          intent: AppAction.commit,
          onPressed: valid && changed
              ? () {
                  releaseDraft();
                  widget.session.configureServer(shared, backend, external ? value : server.browser);
                }
              : null,
          child: Text(l.desktopRestart),
        ),
      ],
      child: TRFlowColumn.group(
        children: [
          if (widget.session.error case final error?) ErrorAlert(error),
          TRSettingsGroup(
            children: [
              TRNavigationRow.staticContent(label: Text(l.authAddress), description: Text(server.url)),
              TRNavigationRow.toggle(
                label: Text(l.desktopShare),
                checked: shared,
                onChanged: (v) => setState(() => shared = v),
              ),
            ],
          ),
          AppText.support(l.desktopShareHint),
          TRSettingsForm(
            children: [
              TRSelect<BrowserBackend>.controlled(
                inlineValue: true,
                presentation: TRSelectPresentation.adaptive(context),
                label: l.desktopBrowserMode,
                value: missing ? null : backend,
                errorText: missing ? l.desktopBrowserMissing : null,
                items: [
                  TRSelectItem(value: BrowserBackend.disabled, label: l.desktopBrowserDisabled),
                  if (available) TRSelectItem(value: BrowserBackend.embedded, label: l.desktopBrowserBundled),
                  TRSelectItem(value: BrowserBackend.cdp, label: l.desktopBrowserExternal),
                ],
                onValueChange: (v) {
                  if (v != null) setState(() => backend = v);
                },
              ),
              if (external)
                TRTextField(
                  label: l.desktopBrowser,
                  controller: browser,
                  placeholder: 'http://127.0.0.1:9222',
                  errorText: valid || value.isEmpty ? null : l.desktopInvalid,
                  onChanged: (_) => setState(() {}),
                ),
            ],
          ),
          if (external) AppText.support(l.desktopBrowserHint),
          AppText.support(l.desktopRestartHint),
        ],
      ),
    );
  }
}
