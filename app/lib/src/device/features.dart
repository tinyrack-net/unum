import 'dart:io' show Platform, exit;

import 'package:flutter/foundation.dart';

import 'capture.dart';
import 'desktop.dart';
import 'device_link.dart';
import 'feature.dart';
import 'location.dart';
import 'mac_menu.dart';
import 'this_computer.dart';

/// Everything this platform offers, for Settings → This device and the
/// device connection. Add a feature here; nothing else changes.
class DeviceFeatures {
  DeviceFeatures._(this.link, this.computer);

  factory DeviceFeatures.inert() => DeviceFeatures._(DeviceLink([]), null);

  final DeviceLink link;

  /// Desktop only: this computer as an environment.
  final ThisComputer? computer;

  bool get isEmpty => link.features.isEmpty && computer == null;

  static DeviceFeatures create({required Future<void> Function() quit}) {
    final features = <PlatformFeature>[];
    final link = DeviceLink(features);
    ThisComputer? computer;
    if (!kIsWeb && (Platform.isWindows || Platform.isLinux)) {
      computer = ThisComputer();
      features.addAll([TrayFeature(onQuit: quit), LaunchAtLoginFeature()]);
    } else if (!kIsWeb && Platform.isMacOS) {
      if (kReleaseMode && ThisComputer.bundled) computer = ThisComputer();
      features.addAll([MacMenuFeature(link, computer), MacLoginFeature()]);
    }
    if (!kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS)) {
      features.add(CaptureFeature());
    }
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      features.add(LocationFeature());
    }
    return DeviceFeatures._(link, computer);
  }

  Future<void> init() async {
    await computer?.init();
    await link.init();
  }

  MacMenuFeature? get menu => link.features.whereType<MacMenuFeature>().firstOrNull;
  VoidCallback? flushDrafts;
  Future<void>? _stopping;
  Future<void> shutdown() => _stopping ??= _shutdown();

  Future<void> _shutdown() async {
    menu?.dispose();
    try {
      await computer?.stop();
    } finally {
      link.dispose();
    }
  }

  /// Stops what runs in the background, then exits.
  static Future<void> quitApp(DeviceFeatures f) async {
    f.flushDrafts?.call();
    await f.shutdown();
    exit(0);
  }
}
