import '../command_lane.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../demo/demo_session.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import 'settings_page.dart' show SettingsCategory;

class BrowserSettings extends StatefulWidget {
  const BrowserSettings({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;

  @override
  State<BrowserSettings> createState() => _BrowserSettingsState();
}

class _BrowserSettingsState extends State<BrowserSettings> with CommandLane, SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;

  @override
  void initState() {
    super.initState();
    widget.session.onScenario(context, 'browser.reset', _reset);
  }

  Future<void> _reset() async {
    final l = context.l10n;
    final approved = await confirmSettingsDanger(
      context,
      title: l.browserResetTitle,
      action: l.browserResetAction,
      description: l.browserResetWarning,
    );
    if (!approved || !mounted) return;
    await run(() async {
      await widget.session.api.resetBrowser();
      if (mounted) {
        TRToast.show(context, message: context.l10n.browserResetDone, variant: TRStatusVariant.success);
      }
    });
  }

  @override
  Widget build(BuildContext context) => SettingsPage(
    pattern: const Preferences(),
    heading: const SettingsHeading.category(SettingsCategory.browser),
    leading: widget.leading,
    error: error,
    children: [
      TRSettingsGroup(
        children: [
          TRNavigationRow(
            label: AppText.destructive(context.l10n.browserResetAction),
            disclosure: false,
            onPressed: busy ? null : _reset,
          ),
        ],
      ),
    ],
  );
}
