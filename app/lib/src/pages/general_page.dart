import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../density_preferences.dart';
import '../l10n/localization.dart';
import '../notifications/settings_section.dart';
import '../session.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

class GeneralSettings extends StatefulWidget {
  const GeneralSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<GeneralSettings> createState() => _GeneralSettingsState();
}

class _GeneralSettingsState extends State<GeneralSettings> {
  AppSession get session => widget.session;

  @override
  void initState() {
    super.initState();
    if (session.mobileNotifications) session.linkNotifications.value?.refresh();
  }

  @override
  Widget build(BuildContext context) {
    final language = LanguagePicker.choice(context);
    final density = DensityPreferencesScope.maybeOf(context);
    return SettingsPage(
      pattern: const Preferences(),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.general),
      children: [
        if (language != null || density != null)
          TRSettingsForm(
            key: SettingsTarget.anchor(context, 'language'),
            children: [
              ?language,
              if (density != null)
                TRSelect<DensityMode>.controlled(
                  inlineValue: true,
                  presentation: TRSelectPresentation.adaptive(context),
                  label: context.l10n.settingsDensity,
                  width: double.infinity,
                  value: density.value,
                  items: [
                    TRSelectItem(value: DensityMode.auto, label: context.l10n.settingsDensityAuto),
                    TRSelectItem(value: DensityMode.standard, label: context.l10n.settingsDensityStandard),
                    TRSelectItem(
                      value: DensityMode.comfortable,
                      label: context.l10n.settingsDensityComfortable,
                    ),
                  ],
                  onValueChange: (mode) {
                    if (mode != null) density.select(mode);
                  },
                ),
            ],
          ),
        ValueListenableBuilder(
          valueListenable: session.linkNotifications,
          builder: (context, push, _) {
            if (push == null && !session.activity.alerts.supported) return const SizedBox.shrink();
            return AlertSettingsSection(
              key: SettingsTarget.anchor(context, 'alerts'),
              push: push,
              preferences: session.activity.preferences,
              requestPermission: session.activity.alerts.requestPermission,
            );
          },
        ),
      ],
    );
  }
}
