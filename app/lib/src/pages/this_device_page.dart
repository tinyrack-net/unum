import '../command_lane.dart';

import 'package:unum_app/src/l10n/localization.dart';

import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../device/feature.dart';
import 'local_server_settings.dart';
import '../device/this_computer.dart';
import '../session.dart';
import '../settings.dart';
import '../text_roles.dart';
import '../widgets.dart';
import '../router.dart';

import 'package:go_router/go_router.dart';

/// Settings → This device: what this app offers, drawn from the platform's
/// feature registry.
class ThisDeviceSettings extends StatefulWidget {
  const ThisDeviceSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<ThisDeviceSettings> createState() => _ThisDeviceSettingsState();
}

class _ThisDeviceSettingsState extends State<ThisDeviceSettings> with CommandLane {
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.session.device.computer?.refreshWsl();
  }

  Future<void> _toggle(Future<void> Function() change) => runCommand(() async {
    try {
      await change();
    } on FeatureException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }, onStart: () => _error = null);

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final config = widget.session.config;
    final address = config == null ? null : CoreConfig.normalize(config.baseUrl);
    final device = widget.session.device;
    final link = device.link;
    return ListenableBuilder(
      listenable: Listenable.merge([link, ?device.computer]),
      builder: (context, _) => SettingsPage(
        pattern: const Preferences(),
        leading: widget.leading,
        heading: const SettingsHeading.category(SettingsCategory.thisDevice),
        error: _error,
        children: [
          if (address != null)
            TRSettingsGroup(
              key: SettingsTarget.anchor(context, 'address'),
              children: [
                TRNavigationRow(
                  leading: const Icon(LucideIcons.server),
                  label: Text(l.authAddress),
                  description: Text(address),
                  trailing: TRTooltip(message: l.commonCopy, child: const Icon(LucideIcons.copy)),
                  disclosure: false,
                  onPressed: () async {
                    try {
                      await Clipboard.setData(ClipboardData(text: address));
                      if (context.mounted) {
                        TRToast.show(context, message: l.addressCopied, variant: TRStatusVariant.success);
                      }
                    } on PlatformException {
                      if (context.mounted) {
                        TRToast.show(context, message: l.copyFailed, variant: TRStatusVariant.danger);
                      }
                    }
                  },
                ),
              ],
            ),
          if (config?.local == true) LocalServerSettings(session: widget.session),
          if (!device.isEmpty)
            Section(
              title: defaultDeviceName(context.l10n),
              description: [
                link.online
                    ? context.l10n.thisConnectedToTheServer
                    : context.l10n.thisNotConnectedToTheServer,
                context.l10n.deviceCapabilities(_kind().toString()),
              ].join(' '),
              child: TRFlowColumn.pageGroups(
                mainAxisSize: MainAxisSize.max,
                children: [
                  if (link.settingsFeatures.isNotEmpty)
                    TRSettingsGroup(
                      children: [
                        for (final f in link.settingsFeatures)
                          TRNavigationRow.staticContent(
                            leading: Icon(f.icon),
                            label: Text(f.title),
                            description: Text(
                              link.supported(f)
                                  ? f.description
                                  : (f.unsupportedReason ?? context.l10n.thisNotAvailableOnThisDevice),
                            ),
                            trailing: TRSwitch(
                              checked: link.enabled(f),
                              disabled: !link.supported(f) || commandBusy,
                              semanticLabel: f.title,
                              onCheckedChange: (v) => _toggle(() => link.set(f, v)),
                            ),
                          ),
                      ],
                    ),
                  if (device.computer case final computer?)
                    _ComputerSwitch(
                      computer: computer,
                      busy: commandBusy,
                      onChanged: (v) => _toggle(() => computer.setEnabled(v)),
                    ),
                ],
              ),
            ),
          if (device.computer case final c? when c.enabled) ...[
            // Commands for this computer are managed with every other MCP service.
            TRFlowColumn.group(
              children: [
                TRSettingsGroup(
                  children: [
                    TRNavigationRow(
                      leading: const Icon(LucideIcons.plug),
                      label: Text(context.l10n.mcpLocalLink),
                      onPressed: () => context.go(Routes.settingsCategory(SettingsCategory.mcp)),
                    ),
                  ],
                ),
                AppText.support(context.l10n.mcpLocalLinkHint),
              ],
            ),
            if (c.discoveryError case final error?) ErrorAlert(error),
            if (c.distributions.isNotEmpty)
              Section(
                title: 'Windows Subsystem for Linux',
                description: context.l10n.wslOnDemand,
                child: TRFlowColumn.group(
                  mainAxisSize: MainAxisSize.max,
                  children: [
                    TRSettingsGroup(
                      children: [
                        for (final d in c.distributions)
                          TRNavigationRow.staticContent(
                            leading: const Icon(LucideIcons.terminal),
                            label: Text(d.name),
                            description: Text(
                              'WSL ${d.version} · ${_status(c.wslState(d.id), c.wslEnabled(d.id))}',
                            ),
                            trailing: TRSwitch(
                              semanticLabel: d.name,
                              checked: c.wslEnabled(d.id),
                              disabled: commandBusy,
                              onCheckedChange: (on) => _toggle(() => c.setWslEnabled(d, on)),
                            ),
                          ),
                      ],
                    ),
                    for (final d in c.distributions)
                      if (c.wslError(d.id) case final message?) ErrorAlert('${d.name}: $message'),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }

  String _status(EnvdState state, bool enabled) => switch (state) {
    EnvdState.running => context.l10n.requestConnected,
    EnvdState.starting => context.l10n.chatConnecting,
    EnvdState.failed => context.l10n.thisNotRunning,
    EnvdState.off => enabled ? context.l10n.chatConnecting : context.l10n.mcpOff,
  };
  String _kind() => switch (DeviceLinkPlatform.current) {
    'android' || 'ios' => context.l10n.devicePhone,
    _ => context.l10n.deviceComputer,
  };
}

/// Platform name without importing dart:io on the web.
abstract final class DeviceLinkPlatform {
  static String get current {
    try {
      return Platform.operatingSystem;
    } catch (_) {
      return 'web';
    }
  }
}

class _ComputerSwitch extends StatelessWidget {
  const _ComputerSwitch({required this.computer, required this.busy, required this.onChanged});
  final ThisComputer computer;
  final bool busy;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = computer;
    final l = context.l10n;
    final status = switch (c.state) {
      EnvdState.running => l.requestConnected,
      EnvdState.starting => l.chatConnecting,
      EnvdState.failed => l.thisNotRunning,
      EnvdState.off => l.mcpOff,
    };
    return TRFlowColumn.group(
      children: [
        TRSettingsGroup(
          key: SettingsTarget.anchor(context, 'computer'),
          children: [
            TRNavigationRow.staticContent(
              leading: const Icon(LucideIcons.monitor),
              label: Text(l.thisUseThisComputer),
              description: Text(
                [
                  ThisComputer.bundled ? l.computerFullAccess : l.thisThisBuildOfUnumDoesNotInclude,
                  if (ThisComputer.bundled && !c.enabled && DeviceLinkPlatform.current == 'windows')
                    l.wslBeforeEnable,
                  if (c.enabled) '${c.name} · $status',
                ].join('\n'),
              ),
              trailing: TRSwitch(
                checked: c.enabled,
                disabled: !ThisComputer.bundled || busy,
                onCheckedChange: onChanged,
                semanticLabel: l.thisUseThisComputer,
              ),
            ),
          ],
        ),
        if (c.error case final message?) ErrorAlert(message),
      ],
    );
  }
}
