import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import '../notifications/settings_section.dart';
import '../session.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

class GeneralSettings extends StatelessWidget {
  const GeneralSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  Widget build(BuildContext context) => SettingsPage(
    pattern: const Preferences(),
    leading: leading,
    heading: const SettingsHeading.category(SettingsCategory.general),
    children: [
      if (LanguagePicker.choice(context) case final language?)
        TRSettingsForm(key: SettingsTarget.anchor(context, 'language'), children: [language]),
      if (session.activity.alerts.supported)
        AlertSettingsSection(
          key: SettingsTarget.anchor(context, 'alerts'),
          preferences: session.activity.preferences,
          requestPermission: session.activity.alerts.requestPermission,
        ),
    ],
  );
}
