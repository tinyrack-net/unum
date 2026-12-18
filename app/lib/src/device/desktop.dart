import 'package:agent_app/src/l10n/localization.dart';

import 'dart:io';

import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:flutter/widgets.dart' show IconData, WidgetsBinding;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart' as wm;

import 'feature.dart';

/// Closing the window hides it to the tray; the app keeps running so its
/// device capabilities and this computer's environment stay online. Quit
/// from the tray menu.
class TrayFeature extends PlatformFeature {
  TrayFeature({required this.onQuit});

  /// Called by the tray's Quit item; the app saves state and exits.
  final Future<void> Function() onQuit;

  TrayIcon? _icon;
  bool _enabled = false;
  bool _hooked = false;

  @override
  String get id => 'tray';

  @override
  String get title => currentMessages.desktopKeepRunningInTheTray;

  @override
  String get description => currentMessages.desktopClosingTheWindowKeepsAGENTInThe;

  @override
  IconData get icon => LucideIcons.panelBottom;

  @override
  bool get defaultEnabled => true;

  @override
  Future<bool> setEnabled(bool enabled) async {
    await apply(enabled);
    return enabled;
  }

  @override
  Future<void> apply(bool enabled) async {
    _enabled = enabled;
    _hookClose();
    if (enabled) {
      _show();
    } else {
      _icon?.setVisible(false);
      _icon?.dispose();
      _icon = null;
    }
  }

  /// The native window exists only after the first frame; until then try
  /// again on each frame.
  void _hookClose() {
    if (_hooked) return;
    final window = wm.WindowManager.instance.getCurrent();
    if (window == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _hookClose());
      return;
    }
    _hooked = true;
    window.addListener((event) {
      if (event is wm.WindowCloseRequestedEvent && _enabled) {
        event.request.cancel();
        window.hide();
      }
    });
  }

  void refreshLanguage() {
    if (_icon == null) return;
    _icon!.setVisible(false);
    _icon!.dispose();
    _icon = null;
    _show();
  }

  void _show() {
    if (_icon != null) return;
    final icon = TrayIcon.create();
    if (icon == null) return;
    icon.icon = ImageAsset.fromAsset('assets/icons/tray.png');
    icon.setTooltip('AGENT');
    final menu = Menu.create()!;
    final open = MenuItem.createWithLabelAndType(currentMessages.desktopOpenAGENT, MenuItemType.normal)!;
    open.addListener((e) {
      if (e is MenuItemClickedEvent) showWindow();
    });
    final quit = MenuItem.createWithLabelAndType(currentMessages.desktopQuit, MenuItemType.normal)!;
    quit.addListener((e) {
      if (e is MenuItemClickedEvent) onQuit();
    });
    menu.addItem(open);
    menu.addSeparator();
    menu.addItem(quit);
    icon.setContextMenu(menu);
    // Left click opens the window; the menu is on right click (Linux
    // panels show the menu themselves).
    icon.setContextMenuTrigger(ContextMenuTrigger.rightClicked);
    icon.addListener((e) {
      if (e is TrayIconClickedEvent || e is TrayIconDoubleClickedEvent) showWindow();
    });
    icon.setVisible(true);
    _icon = icon;
  }

  static void showWindow() {
    final w = wm.WindowManager.instance.getCurrent();
    w?.show();
    w?.focus();
  }
}

/// Hides the window right after start (started at sign-in, see
/// [LaunchAtLoginFeature]); the tray brings it back.
void hideWindowAtStart() {
  WidgetsBinding.instance.addPostFrameCallback((_) => wm.WindowManager.instance.getCurrent()?.hide());
}

/// Starts AGENT when the user signs in to the computer, hidden in the tray.
class LaunchAtLoginFeature extends PlatformFeature {
  /// Argument the app gets when started at sign-in: start hidden.
  static const hiddenArg = '--hidden';

  @override
  String get id => 'launch_at_login';

  @override
  String get title => currentMessages.desktopStartWhenISignIn;

  @override
  String get description => currentMessages.desktopAGENTStartsInTheTrayWhenYou;

  @override
  IconData get icon => LucideIcons.power;

  @override
  Future<bool> isSupported() async => LaunchAtLogin.isSupported();

  @override
  Future<bool> setEnabled(bool enabled) async {
    final l = LaunchAtLogin.createWithIdAndDisplayName('net.tinyrack.agent', 'AGENT');
    if (l == null) throw FeatureException(currentMessages.desktopThisSystemDoesNotSupportStartingApps);
    try {
      l.setProgram(Platform.resolvedExecutable, const [hiddenArg]);
      final ok = enabled ? l.enable() : l.disable();
      if (!ok) throw FeatureException(currentMessages.desktopCouldNotChangeTheSignInItem);
      return l.isEnabled;
    } finally {
      l.dispose();
    }
  }

  /// The system setting is the truth; the stored choice is only a hint.
  Future<bool> isEnabledInSystem() async {
    final l = LaunchAtLogin.createWithIdAndDisplayName('net.tinyrack.agent', 'AGENT');
    if (l == null) return false;
    try {
      return l.isEnabled;
    } finally {
      l.dispose();
    }
  }
}
