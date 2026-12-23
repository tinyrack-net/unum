import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import '../widgets.dart';
import 'preferences.dart';

class AlertSettingsSection extends StatefulWidget {
  const AlertSettingsSection({required this.preferences, required this.requestPermission, super.key});

  final AlertPreferences preferences;
  final Future<bool> Function() requestPermission;

  @override
  State<AlertSettingsSection> createState() => _AlertSettingsSectionState();
}

class _AlertSettingsSectionState extends State<AlertSettingsSection> {
  bool _busy = false;
  String? _error;

  Future<void> _change(Future<void> Function() save, {bool enabling = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // Browser permission prompts must start directly from the user gesture.
      if (enabling && !await widget.requestPermission()) {
        if (mounted) _error = context.l10n.alertPermission;
        return;
      }
      if (mounted) await save();
    } catch (_) {
      if (mounted) _error = context.l10n.alertSaveFailed;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final prefs = widget.preferences;
    Widget toggle(String label, bool value, Future<void> Function(bool) save) => TRNavigationRow.toggle(
      label: Text(label),
      checked: value,
      onChanged: _busy ? null : (on) => _change(() => save(on)),
    );
    return ListenableBuilder(
      listenable: prefs,
      builder: (context, _) => Section.list(
        title: l.alertSettings,
        description: l.alertBackground,
        children: [
          TRNavigationRow.toggle(
            label: Text(l.alertEnabled),
            checked: prefs.enabled,
            onChanged: _busy ? null : (on) => _change(() => prefs.setEnabled(on), enabling: on),
          ),
          if (_error case final error?) ErrorAlert(error),
          if (prefs.enabled) ...[
            toggle(l.alertCompleted, prefs.completed, prefs.setCompleted),
            toggle(l.alertWaiting, prefs.waiting, prefs.setWaiting),
            toggle(l.alertFailed, prefs.failed, prefs.setFailed),
            toggle(l.alertShowTitle, prefs.showTitle, prefs.setShowTitle),
            TRSelect<int>.controlled(
              inlineValue: true,
              presentation: TRSelectPresentation.adaptive(context),
              width: double.infinity,
              label: l.alertMinimum,
              value: prefs.minimumSeconds,
              enabled: !_busy,
              items: [
                for (final seconds in AlertPreferences.minimumOptions)
                  TRSelectItem(
                    value: seconds,
                    label: seconds == 0 ? l.alertAnyDuration : l.activitySeconds('$seconds'),
                  ),
              ],
              onValueChange: (seconds) {
                if (seconds != null) _change(() => prefs.setMinimumSeconds(seconds));
              },
            ),
          ],
        ],
      ),
    );
  }
}
