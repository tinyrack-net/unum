import '../action_roles.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';

enum UpdateRole { mobile, desktop, host }

class UpdatePrompt extends StatelessWidget {
  const UpdatePrompt({super.key, required this.version, required this.role});

  final String version;
  final UpdateRole role;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return TRAlertDialog(
      title: Text(l.updateTitle(version)),
      description: Text(switch (role) {
        UpdateRole.mobile => l.updatePrompt,
        UpdateRole.desktop => l.updateDesktopPrompt,
        UpdateRole.host => l.updateHostPrompt,
      }),
      actions: [
        TRButton(
          appearance: AppAction.alternative,
          onPressed: () => Navigator.pop(context, false),
          child: Text(l.updateLater),
        ),
        TRButton(
          intent: AppAction.commit,
          onPressed: () => Navigator.pop(context, true),
          child: Text(role == UpdateRole.mobile ? l.updateInstall : l.updateInstallRestart),
        ),
      ],
    );
  }
}

class UpdateProgress extends StatelessWidget {
  const UpdateProgress({super.key, required this.version, required this.percent, this.restart = false});

  final String version;

  final bool restart;

  /// Null once verification has finished and the installer is starting.
  final int? percent;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final value = percent;
    return TRAlertDialog(
      title: Text(l.updateTitle(version)),
      description: Text(switch (value) {
        null => restart ? l.updatePreparingRestart : l.updatePreparing,
        0 => l.updateDownloading,
        100 => l.updateVerifying,
        _ => l.updateProgress(value),
      }),
      content: TRProgress(value: value != null && value > 0 && value < 100 ? value.toDouble() : null),
    );
  }
}
