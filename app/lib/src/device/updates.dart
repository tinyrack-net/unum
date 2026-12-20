import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import 'features.dart';
import 'update_dialog.dart';
import 'update_io.dart';
import 'update_release.dart';

const updatesEnabled = !kIsWeb && kReleaseMode && String.fromEnvironment('UNUM_DISTRIBUTION') == 'github';

class UpdateMonitor {
  Timer? _timer;
  AppLifecycleListener? _listener;
  DateTime? _checked;

  void start(BuildContext? Function() context, DeviceFeatures device) {
    if (!updatesEnabled) return;
    void check() {
      if (_listener == null || WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      final current = context();
      final now = DateTime.now();
      if (current == null || (_checked != null && now.difference(_checked!) < const Duration(hours: 12))) {
        return;
      }
      _checked = now;
      _timer?.cancel();
      _timer = Timer(const Duration(hours: 12), check);
      unawaited(checkUpdates(current, device));
    }

    _listener = AppLifecycleListener(onResume: check);
    WidgetsBinding.instance.addPostFrameCallback((_) => check());
  }

  void dispose() {
    _listener?.dispose();
    _listener = null;
    _timer?.cancel();
  }
}

enum _Check { idle, automatic, manual }

final _check = ValueNotifier(_Check.idle);

class UpdateRow extends StatelessWidget {
  const UpdateRow({required this.device, this.builder, super.key});
  final Widget Function(TRNavigationRow row)? builder;
  final DeviceFeatures device;
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: _check,
    builder: (context, state, _) {
      final row = TRNavigationRow(
        leading: state == _Check.idle ? const Icon(LucideIcons.refreshCw) : const TRSpinner(),
        label: Text(state == _Check.idle ? context.l10n.updateCheck : context.l10n.updateChecking),
        disclosure: false,
        onPressed: state == _Check.manual ? null : () => checkUpdates(context, device, manual: true),
      );
      return builder?.call(row) ?? row;
    },
  );
}

String? _dismissed;

Future<void> checkUpdates(BuildContext context, DeviceFeatures device, {bool manual = false}) async {
  if (!updatesEnabled) return;
  await runUpdateCheck(context, device, manual: manual);
}

@visibleForTesting
Future<void> runUpdateCheck(
  BuildContext context,
  DeviceFeatures device, {
  required bool manual,
  Future<UpdateTarget?> Function() detect = detectTarget,
  Future<UpdateRelease?> Function(UpdateTarget) lookup = latest,
}) async {
  if (_check.value != _Check.idle) {
    // A manual request joins the automatic check and opts into its result.
    if (manual) _check.value = _Check.manual;
    return;
  }
  _check.value = manual ? _Check.manual : _Check.automatic;
  bool requested() => _check.value == _Check.manual;
  var installing = false;
  try {
    final target = await detect();
    if (!context.mounted) return;
    if (target == null) {
      if (requested()) {
        TRToast.show(context, message: context.l10n.updateManaged, variant: TRStatusVariant.neutral);
      }
      return;
    }
    final release = await lookup(target);
    if (!context.mounted) return;
    if (release == null) {
      if (requested()) {
        TRToast.show(context, message: context.l10n.updateCurrent, variant: TRStatusVariant.success);
      }
      return;
    }
    if (!requested() && _dismissed == release.version) return;
    final approved = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => UpdatePrompt(
        version: release.version,
        role: target == UpdateTarget.android
            ? UpdateRole.mobile
            : device.server?.running == true
            ? UpdateRole.host
            : UpdateRole.desktop,
      ),
    );
    if (approved != true) {
      _dismissed = release.version;
      return;
    }
    installing = true;
    if (!await authorize(target)) {
      if (context.mounted) {
        TRToast.show(context, message: context.l10n.updateAllow, variant: TRStatusVariant.neutral);
      }
      return;
    }
    if (!context.mounted) return;
    final percent = ValueNotifier<int?>(0);
    final overlay = Navigator.of(context, rootNavigator: true).overlay!;
    final progress = OverlayEntry(
      builder: (context) => Stack(
        children: [
          ModalBarrier(dismissible: false, color: context.tinyrackTheme.scrim),
          ValueListenableBuilder<int?>(
            valueListenable: percent,
            builder: (context, value, _) => UpdateProgress(version: release.version, percent: value),
          ),
        ],
      ),
    );
    overlay.insert(progress);
    try {
      final File file = await download(release, target, (value) => percent.value = value);
      percent.value = null;
      await install(file, target, () => DeviceFeatures.quitApp(device));
    } finally {
      progress.remove();
      progress.dispose();
      percent.dispose();
    }
  } catch (_) {
    if ((requested() || installing) && context.mounted) {
      TRSnackbar.show(
        context,
        message: context.l10n.updateFailed,
        actionLabel: context.l10n.routerRetry,
        onAction: () {
          if (context.mounted) checkUpdates(context, device, manual: true);
        },
      );
    }
  } finally {
    _check.value = _Check.idle;
  }
}
