import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import '../widgets.dart';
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

bool _busy = false;
String? _dismissed;

Future<void> checkUpdates(BuildContext context, DeviceFeatures device, {bool manual = false}) async {
  if (!updatesEnabled || _busy) return;
  _busy = true;
  var notify = manual;
  try {
    final target = await detectTarget();
    if (!context.mounted) return;
    if (target == null) {
      if (manual) snack(context, context.l10n.updateManaged);
      return;
    }
    final release = await latest(target);
    if (!context.mounted) return;
    if (release == null) {
      if (manual) snack(context, context.l10n.updateCurrent);
      return;
    }
    if (!manual && _dismissed == release.version) return;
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
    notify = true;
    if (!await authorize(target)) {
      if (context.mounted) snack(context, context.l10n.updateAllow);
      return;
    }
    if (!context.mounted) return;
    final percent = ValueNotifier<int?>(0);
    final overlay = Navigator.of(context, rootNavigator: true).overlay!;
    final progress = OverlayEntry(
      builder: (context) => Stack(
        children: [
          const ModalBarrier(dismissible: false, color: Colors.black54),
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
    if (notify && context.mounted) snack(context, context.l10n.updateFailed);
  } finally {
    _busy = false;
  }
}
