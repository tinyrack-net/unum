import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart' show HardwareKeyboard, KeyEvent;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import 'features.dart';
import 'this_computer.dart';
import 'update_dialog.dart';
import 'update_io.dart';
import 'update_release.dart';

const updatesEnabled = !kIsWeb && kReleaseMode && String.fromEnvironment('UNUM_DISTRIBUTION') == 'github';

const _autoKey = 'updates.automatic';
final automaticUpdates = ValueNotifier<bool?>(null);

Future<void> loadAutomaticUpdates() async {
  final prefs = await SharedPreferences.getInstance();
  final saved = prefs.getBool(_autoKey);
  final enabled = saved ?? await installerAutomaticDefault();
  if (saved == null) await prefs.setBool(_autoKey, enabled);
  automaticUpdates.value = enabled;
}

Future<void> setAutomaticUpdates(bool enabled) async {
  if (!await (await SharedPreferences.getInstance()).setBool(_autoKey, enabled)) {
    throw StateError('Unable to save preference');
  }
  automaticUpdates.value = enabled;
}

class UpdateMonitor {
  Timer? _timer;
  AppLifecycleListener? _listener;
  DateTime? _checked;
  DeviceFeatures? _device;
  void _hostChanged() {
    final computer = _device?.computer;
    _device?.link.reportHost(computer?.state == EnvdState.running ? computer?.name : null);
  }

  final _quiet = Stopwatch();
  void _pointer(PointerEvent event) {
    if (event.down || event is PointerSignalEvent) _quiet.reset();
  }

  bool _key(KeyEvent event) {
    _quiet.reset();
    return false;
  }

  void start(BuildContext? Function() context, DeviceFeatures device, {required bool Function() busy}) {
    if (!updatesEnabled) return;
    _device = device;
    final desktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;
    final interval = Duration(hours: desktop ? 6 : 12);
    bool configured = false;
    String? previousFailure;
    bool idle() => !busy() && !device.link.busy && _quiet.elapsed >= const Duration(seconds: 30);
    Future<void> run({bool remote = false}) async {
      final current = context();
      if (_device == null || current == null || !configured) return;
      final epoch = device.link.sessionEpoch;
      final unattended = remote || automaticUpdates.value == true;
      await runUpdateCheck(
        current,
        device,
        manual: false,
        unattended: unattended,
        idle: idle,
        allowed: () =>
            _device != null && (remote ? epoch == device.link.sessionEpoch : automaticUpdates.value == true),
      );
    }

    void check() {
      if (_device == null || !configured) return;
      final current = context();
      if (current == null || !current.mounted) return;
      if (!desktop && WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      final now = DateTime.now();
      if (_checked != null && now.difference(_checked!) < interval) return;
      _checked = now;
      _timer?.cancel();
      _timer = Timer(interval, check);
      final failure = previousFailure;
      if (failure != null) {
        previousFailure = null;
        if (device.link.onRequestUpdate != null) device.link.reportUpdate('failed');
        showUpdateFailure(current, device, failure);
        return;
      }
      unawaited(run());
    }

    _listener = AppLifecycleListener(onResume: check);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (_device == null) return;
      if (Platform.isWindows) {
        try {
          previousFailure = await takeWindowsUpdateFailure();
        } catch (e) {
          debugPrint('Update failure report: $e');
        }
        if (_device == null) return;
      }
      if (desktop && const String.fromEnvironment('UNUM_UPDATE_PUBLIC_KEY').isNotEmpty) {
        try {
          final target = await detectTarget();
          if (target != null && target != UpdateTarget.android && _device != null) {
            await loadAutomaticUpdates();
            if (_device == null) return;
            _quiet.start();
            GestureBinding.instance.pointerRouter.addGlobalRoute(_pointer);
            HardwareKeyboard.instance.addHandler(_key);
            device.link.onRequestUpdate = () => unawaited(run(remote: true));
            device.link.reportUpdate('idle');
            device.computer?.addListener(_hostChanged);
            _hostChanged();
          }
        } catch (e) {
          debugPrint('Update setup: $e');
        }
      }
      configured = true;
      check();
    });
  }

  void dispose() {
    _device?.computer?.removeListener(_hostChanged);
    _device?.link.onRequestUpdate = null;
    _device = null;
    if (_quiet.isRunning) {
      GestureBinding.instance.pointerRouter.removeGlobalRoute(_pointer);
      HardwareKeyboard.instance.removeHandler(_key);
      _quiet.stop();
    }
    _listener?.dispose();
    _timer?.cancel();
  }
}

@visibleForTesting
void showUpdateFailure(BuildContext context, DeviceFeatures device, String stage) {
  final l = context.l10n;
  TRSnackbar.show(
    context,
    message: switch (stage) {
      'check' => l.updateCheckFailed,
      'download' => l.updateDownloadFailed,
      'verify' => l.updateVerifyFailed,
      'shutdown' => l.updateShutdownFailed,
      'install' => l.updateInstallFailed,
      'restart' => l.updateRestartFailed,
      'rollback' => l.updateRollbackFailed,
      _ => l.updateFailed,
    },
    variant: TRStatusVariant.danger,
    actionLabel: l.routerRetry,
    onAction: () {
      if (context.mounted) checkUpdates(context, device, manual: true);
    },
  );
}

enum _Check { idle, automatic, manual, unattended }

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
        onPressed: state == _Check.manual || state == _Check.unattended
            ? null
            : () => checkUpdates(context, device, manual: true),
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
  bool unattended = false,
  bool Function()? idle,
  bool Function()? allowed,
  Future<void> Function(UpdateRelease) authenticate = verifyUnattended,
  Future<File> Function(UpdateRelease, UpdateTarget, void Function(int)) fetch = download,
  Future<void> Function(File, UpdateTarget, Future<void> Function()) apply = install,
  Future<UpdateTarget?> Function() detect = detectTarget,
  Future<UpdateRelease?> Function(UpdateTarget) lookup = latest,
}) async {
  if (_check.value != _Check.idle) {
    // A manual request joins the automatic check and opts into its result.
    if (manual && _check.value == _Check.automatic) _check.value = _Check.manual;
    if (unattended && _check.value != _Check.unattended) {
      final done = Completer<void>();
      void finished() {
        if (_check.value == _Check.idle) done.complete();
      }

      _check.addListener(finished);
      await done.future;
      _check.removeListener(finished);
      if (context.mounted && allowed?.call() == true) {
        await runUpdateCheck(
          context,
          device,
          manual: false,
          unattended: true,
          idle: idle,
          allowed: allowed,
          authenticate: authenticate,
          fetch: fetch,
          apply: apply,
          detect: detect,
          lookup: lookup,
        );
      }
    }
    return;
  }
  void report(String state) {
    if (device.link.onRequestUpdate != null) device.link.reportUpdate(state);
  }

  report('checking');
  _check.value = unattended
      ? _Check.unattended
      : manual
      ? _Check.manual
      : _Check.automatic;
  bool requested() => _check.value == _Check.manual;
  var installing = false;
  var stage = 'check';
  try {
    final target = await detect();
    if (!context.mounted) return;
    if (target == null || (unattended && target == UpdateTarget.android)) {
      report('failed');
      if (requested()) {
        TRToast.show(context, message: context.l10n.updateManaged, variant: TRStatusVariant.neutral);
      }
      return;
    }
    final release = await lookup(target);
    if (!context.mounted) return;
    if (release == null) {
      report('current');
      if (requested()) {
        TRToast.show(context, message: context.l10n.updateCurrent, variant: TRStatusVariant.success);
      }
      return;
    }
    report('available');
    if (unattended) {
      bool valid() => context.mounted && allowed?.call() == true;
      if (!valid()) return;
      stage = 'verify';
      await authenticate(release);
      if (!valid()) return;
      report('downloading');
      stage = 'download';
      final file = await fetch(release, target, (value) {
        if (value == 100) stage = 'verify';
      });
      try {
        while (valid() && idle?.call() != true) {
          report('waiting');
          await Future<void>.delayed(const Duration(seconds: 5));
        }
        if (!valid()) {
          report('available');
          return;
        }
        // A verified package may have waited on disk for hours. Check it again at handoff.
        if (target == UpdateTarget.windowsSetup || target == UpdateTarget.windowsPortable) {
          stage = 'verify';
          await release.verify(file.openRead());
          if (!valid()) return;
        }
        stage = 'install';
        report('installing');
        await apply(file, target, () async {
          stage = 'shutdown';
          if (!valid() || idle?.call() != true) throw StateError('Update interrupted');
          await DeviceFeatures.quitApp(device);
        });
      } finally {
        await discardUpdateDownload(file);
      }
      return;
    }
    if (!requested() && target != UpdateTarget.android && device.link.onRequestUpdate != null) {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        TRSnackbar.show(
          context,
          message: context.l10n.updateAvailable,
          actionLabel: context.l10n.updateCheck,
          onAction: () {
            if (context.mounted) checkUpdates(context, device, manual: true);
          },
        );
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
    stage = 'install';
    if (!await authorize(target)) {
      if (context.mounted) {
        TRToast.show(context, message: context.l10n.updateAllow, variant: TRStatusVariant.neutral);
      }
      return;
    }
    if (!context.mounted) return;
    final percent = ValueNotifier<int?>(0);
    final navigator = Navigator.of(context, rootNavigator: true);
    ModalRoute<void>? progress;
    unawaited(
      showTRAlertDialog<void>(
        context: context,
        builder: (context) {
          progress = ModalRoute.of<void>(context);
          return PopScope(
            canPop: false,
            child: ValueListenableBuilder<int?>(
              valueListenable: percent,
              builder: (context, value, _) => UpdateProgress(
                version: release.version,
                percent: value,
                restart: target != UpdateTarget.android,
              ),
            ),
          );
        },
      ),
    );
    void closeProgress() {
      final route = progress;
      if (route != null && route.isActive) navigator.removeRoute(route);
    }

    try {
      report('downloading');
      stage = 'download';
      final File file;
      try {
        file = await fetch(release, target, (value) {
          if (value == 100) stage = 'verify';
          percent.value = value;
        });
      } on FormatException {
        // Size mismatches can fail verification before progress reaches 100%.
        stage = 'verify';
        rethrow;
      }
      try {
        stage = 'install';
        percent.value = null;
        report('installing');
        await apply(file, target, () async {
          stage = 'shutdown';
          await DeviceFeatures.quitApp(device);
        });
      } finally {
        await discardUpdateDownload(file);
      }
    } finally {
      // A download can fail before the dialog's first build.
      if (progress == null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => closeProgress());
      } else {
        closeProgress();
      }
    }
  } catch (error) {
    report('failed');
    if (!kIsWeb && Platform.isWindows && updatesEnabled) {
      await logWindowsUpdateFailure(stage, error);
    }
    if ((requested() || installing) && context.mounted) {
      showUpdateFailure(context, device, stage);
    }
  } finally {
    _check.value = _Check.idle;
  }
}
