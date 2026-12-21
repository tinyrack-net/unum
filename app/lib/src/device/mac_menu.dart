import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:lucide_flutter/lucide_flutter.dart';

import '../l10n/localization.dart';
import 'device_link.dart';
import 'feature.dart';
import 'this_computer.dart';

const _channel = MethodChannel('net.tinyrack.unum/menu');

/// One status item for the live session, never the demo's router or credentials.
class MacMenuFeature extends PlatformFeature {
  MacMenuFeature(this.link, this.computer);
  final DeviceLink link;
  final ThisComputer? computer;
  VoidCallback? openSettings;
  bool _enabled = false;
  bool _initialized = false;

  @override
  String get id => 'tray';
  @override
  String get title => currentMessages.macMenuTitle;
  @override
  String get description => currentMessages.macMenuDescription;
  @override
  IconData get icon => LucideIcons.panelTop;
  @override
  bool get defaultEnabled => true;

  @override
  Future<void> apply(bool enabled) async {
    if (!_initialized) {
      _channel.setMethodCallHandler((call) async {
        if (call.method != 'settings') throw MissingPluginException();
        openSettings?.call();
      });
      link.addListener(refresh);
      computer?.addListener(refresh);
      _initialized = true;
    }
    await _update(enabled);
    _enabled = enabled;
  }

  @override
  Future<bool> setEnabled(bool enabled) async {
    await apply(enabled);
    return enabled;
  }

  void refresh() {
    if (_initialized) unawaited(_update(_enabled));
  }

  Future<void> _update(bool enabled) {
    final l = currentMessages;
    final state = switch (computer?.state) {
      EnvdState.running => l.requestConnected,
      EnvdState.starting => l.chatConnecting,
      EnvdState.failed => l.thisNotRunning,
      EnvdState.off => l.mcpOff,
      null => null,
    };
    return _channel.invokeMethod<void>('update', <String, String>{
      'settings': l.settingsTitle,
      'close': l.windowClose,
      if (enabled) ...{
        'open': l.desktopOpenUnum,
        'quit': l.macQuit,
        'server': link.online ? l.thisConnectedToTheServer : l.thisNotConnectedToTheServer,
        if (state != null) 'computer': '${l.settingsThisDevice} · $state',
      },
    });
  }

  void dispose() {
    if (!_initialized) return;
    _initialized = false;
    link.removeListener(refresh);
    computer?.removeListener(refresh);
    _channel.setMethodCallHandler(null);
  }
}

/// macOS owns this setting. Reading preferences must never register a login item.
class MacLoginFeature extends PlatformFeature {
  @override
  String get id => 'launch_at_login';
  @override
  String get title => currentMessages.desktopStartWhenISignIn;
  @override
  String get description => currentMessages.macLoginDescription;
  @override
  String get unsupportedReason => currentMessages.desktopThisSystemDoesNotSupportStartingApps;
  @override
  IconData get icon => LucideIcons.power;

  Future<String?> status() => _channel.invokeMethod<String>('loginStatus');
  @override
  Future<bool> isSupported() async => await status() != 'unsupported';
  @override
  Future<bool> initialEnabled(bool stored) async => await status() == 'enabled';

  @override
  Future<bool> setEnabled(bool enabled) async {
    try {
      final next = await _channel.invokeMethod<String>('setLogin', enabled);
      if (next == 'approval') throw FeatureException(currentMessages.macLoginApproval);
      if (next != (enabled ? 'enabled' : 'disabled')) {
        throw FeatureException(currentMessages.desktopCouldNotChangeTheSignInItem);
      }
      return enabled;
    } on PlatformException {
      throw FeatureException(currentMessages.desktopCouldNotChangeTheSignInItem);
    }
  }
}
