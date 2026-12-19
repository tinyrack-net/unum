import 'dart:io' show Platform, exit;

import 'package:flutter/foundation.dart';

import 'desktop.dart';
import 'device_link.dart';
import 'feature.dart';
import 'location.dart';
import 'local_server.dart';
import 'this_computer.dart';

/// Everything this platform offers, for Settings → This device and the
/// device connection. Add a feature here; nothing else changes.
class DeviceFeatures {
  DeviceFeatures._(this.link, this.computer, this.server);

  factory DeviceFeatures.inert() => DeviceFeatures._(DeviceLink([]), null, null);

  final DeviceLink link;

  /// Desktop only: this computer as an environment.
  final ThisComputer? computer;
  final LocalServer? server;

  bool get isEmpty => link.features.isEmpty && computer == null;

  static DeviceFeatures create({required Future<void> Function() quit, LocalServer? localServer}) {
    final features = <PlatformFeature>[];
    ThisComputer? computer;
    if (!kIsWeb && (Platform.isWindows || Platform.isLinux)) {
      computer = ThisComputer();
      features.addAll([TrayFeature(onQuit: quit), LaunchAtLoginFeature()]);
    } else if (!kIsWeb && Platform.isMacOS && kReleaseMode && ThisComputer.bundled) {
      computer = ThisComputer();
    }
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      features.add(LocationFeature());
    }
    return DeviceFeatures._(
      DeviceLink(features),
      computer,
      computer == null ? null : localServer ?? LocalServer(),
    );
  }

  Future<void> init() async {
    await computer?.init();
    await link.init();
  }

  /// Stops what runs in the background, then exits.
  static Future<void> quitApp(DeviceFeatures f) async {
    await f.computer?.stop();
    f.link.dispose();
    await f.server?.stop();
    exit(0);
  }
}
