import 'dart:io' show Platform, exit;

import 'package:flutter/foundation.dart';

import '../core_client.dart';
import 'desktop.dart';
import 'device_link.dart';
import 'feature.dart';
import 'location.dart';
import 'this_computer.dart';

/// Everything this platform offers, for Settings → This device and the
/// device connection. Add a feature here; nothing else changes.
class DeviceFeatures {
  DeviceFeatures._(this.link, this.computer);

  final DeviceLink link;

  /// Desktop only: this computer as an environment.
  final ThisComputer? computer;

  bool get isEmpty => link.features.isEmpty;

  static DeviceFeatures create({
    required CoreConfig? Function() config,
    required Future<void> Function() quit,
  }) {
    final features = <PlatformFeature>[];
    ThisComputer? computer;
    if (!kIsWeb && (Platform.isWindows || Platform.isLinux)) {
      computer = ThisComputer(config: () => config()!);
      features.addAll([TrayFeature(onQuit: quit), LaunchAtLoginFeature(), ThisComputerFeature(computer)]);
    }
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      features.add(LocationFeature());
    }
    return DeviceFeatures._(DeviceLink(features), computer);
  }

  Future<void> init() async {
    await computer?.load();
    await link.init();
  }

  /// Stops what runs in the background, then exits.
  static Future<void> quitApp(DeviceFeatures f) async {
    await f.computer?.stop();
    f.link.dispose();
    exit(0);
  }
}
