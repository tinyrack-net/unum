import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../connect/mobile_push.dart';
import '../l10n/localization.dart';
import '../widgets.dart';
import '../settings_framework.dart';
import 'preferences.dart';

class AlertSettingsSection extends StatefulWidget {
  const AlertSettingsSection({
    required this.preferences,
    required this.requestPermission,
    this.push,
    super.key,
  });

  final MobilePush? push;
  final AlertPreferences preferences;
  final Future<bool> Function() requestPermission;

  @override
  State<AlertSettingsSection> createState() => _AlertSettingsSectionState();
}

class _AlertSettingsSectionState extends State<AlertSettingsSection> {
  bool _busy = false;
  String? _error;

  Future<void> _change(Future<void> Function() save, {bool enabling = false, bool detail = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // Browser permission prompts must start directly from the user gesture.
      final push = widget.push;
      if (enabling && !await (push?.requestPermission() ?? widget.requestPermission())) {
        if (mounted && push == null) _error = context.l10n.alertPermission;
        return;
      }
      if (!mounted || widget.push != push) return;
      await save();
      if (detail && push != null && push.enabled) await push.update();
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
    final push = widget.push;
    return ListenableBuilder(
      listenable: Listenable.merge([prefs, push]),
      builder: (context, _) {
        if (push?.availability == PushAvailability.checking) {
          return Section.list(
            title: l.alertSettings,
            children: [TRSpinner(label: l.demoLoading)],
          );
        }
        final notice = switch (push?.availability) {
          PushAvailability.localUnsupported => l.alertLocalUnsupported,
          PushAvailability.disabledByAdmin => l.alertDisabledByAdmin,
          PushAvailability.unsupported => l.alertServerUnsupported,
          _ => null,
        };
        if (notice != null) {
          return Section.list(
            title: l.alertSettings,
            children: [TRNavigationRow.staticContent(label: Text(notice))],
          );
        }
        final busy = _busy || push?.submitting == true;
        final enabled = push?.enabled ?? prefs.enabled;
        final uncertain = push?.statusFailed == true || push?.canResetGrant == true;
        Widget toggle(String label, bool value, Future<void> Function(bool) save) => TRNavigationRow.toggle(
          label: Text(label),
          checked: value,
          onChanged: busy || uncertain ? null : (on) => _change(() => save(on), detail: true),
        );
        return Section.list(
          title: l.alertSettings,
          description: push == null ? l.alertBackground : l.connectPushHint,
          children: [
            if (push?.statusFailed != true || enabled)
              TRNavigationRow.toggle(
                label: Text(l.alertEnabled),
                checked: enabled,
                onChanged: busy || push != null && !enabled && !push.canEnable
                    ? null
                    : (on) => _change(() => push?.setEnabled(on) ?? prefs.setEnabled(on), enabling: on),
              ),
            if (_error case final error?) ErrorAlert(error),
            if (push != null) ...[
              if (uncertain)
                TRNavigationRow.staticContent(
                  label: Text(
                    push.statusFailed
                        ? l.alertStatusFailed
                        : push.registration == PushRegistration.pending
                        ? l.connectPushPending
                        : l.connectPushUnknown,
                  ),
                  trailing: TRButton(
                    appearance: AppAction.retry,
                    onPressed: busy ? null : () => _change(push.refresh),
                    child: Text(l.commonTryAgain),
                  ),
                )
              else if (push.permissionDenied)
                InlineError(l.alertMobilePermission)
              else if (push.registration == PushRegistration.pending)
                TRNavigationRow.staticContent(label: Text(l.connectPushPending))
              else if (push.registration == PushRegistration.failed)
                InlineError(l.connectPushFailed),
            ],
            if (push != null && push.canResetGrant && !push.statusFailed)
              settingsDangerRow(
                label: l.linkResetPush,
                busy: _busy,
                dirty: false,
                onPressed: () async {
                  final confirmed = await confirmSettingsDanger(
                    context,
                    title: l.linkResetPush,
                    action: l.linkResetPush,
                    description: l.alertResetDescription,
                  );
                  if (mounted &&
                      confirmed &&
                      widget.push == push &&
                      push.canResetGrant &&
                      !push.statusFailed) {
                    await _change(() => push.setEnabled(false));
                  }
                },
              ),
            if (enabled) ...[
              toggle(l.alertCompleted, prefs.completed, prefs.setCompleted),
              toggle(l.alertWaiting, prefs.waiting, prefs.setWaiting),
              toggle(l.alertFailed, prefs.failed, prefs.setFailed),
              if (push == null) toggle(l.alertShowTitle, prefs.showTitle, prefs.setShowTitle),
              TRSelect<int>.controlled(
                inlineValue: true,
                presentation: TRSelectPresentation.adaptive(context),
                width: double.infinity,
                label: l.alertMinimum,
                value: prefs.minimumSeconds,
                enabled: !busy && !uncertain,
                items: [
                  for (final seconds in AlertPreferences.minimumOptions)
                    TRSelectItem(
                      value: seconds,
                      label: seconds == 0 ? l.alertAnyDuration : l.activitySeconds('$seconds'),
                    ),
                ],
                onValueChange: (seconds) {
                  if (seconds != null) _change(() => prefs.setMinimumSeconds(seconds), detail: true);
                },
              ),
            ],
          ],
        );
      },
    );
  }
}
