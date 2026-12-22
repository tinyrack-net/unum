import 'package:unum_app/src/l10n/localization.dart';

import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'dart:io' show Platform;

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../device/feature.dart';
import 'local_server_settings.dart';
import '../device/this_computer.dart';
import '../notifications/settings_section.dart';
import '../session.dart';
import '../settings.dart';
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

class _ThisDeviceSettingsState extends State<ThisDeviceSettings> {
  final Set<String> _busy = {};
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.session.device.computer?.refreshWsl();
  }

  Future<void> _toggle(PlatformFeature f, bool on) async {
    setState(() {
      _busy.add(f.id);
      _error = null;
    });
    try {
      await widget.session.device.link.set(f, on);
    } on FeatureException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy.remove(f.id));
    }
  }

  @override
  Widget build(BuildContext context) {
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
          ListenableBuilder(
            listenable: Listenable.merge([widget.session.groupTools, widget.session.pageTurns]),
            builder: (context, _) => TRSettingsForm(
              children: [
                ?LanguagePicker.choice(context),
                TRNavigationRow.toggle(
                  label: Text(context.l10n.chatPageTurns),
                  checked: widget.session.pageTurns.value,
                  onChanged: widget.session.setPageTurns,
                ),
                TRNavigationRow.toggle(
                  label: Text(context.l10n.chatGroupTools),
                  checked: widget.session.groupTools.value,
                  onChanged: widget.session.setGroupTools,
                ),
              ],
            ),
          ),
          if (widget.session.activity.alerts.supported)
            AlertSettingsSection(
              preferences: widget.session.activity.preferences,
              requestPermission: widget.session.activity.alerts.requestPermission,
            ),
          if (widget.session.config?.local == true) LocalServerSettings(session: widget.session),
          if (!device.isEmpty)
            Section(
              title: defaultDeviceName(context.l10n),
              description: [
                link.online
                    ? context.l10n.thisConnectedToTheServer
                    : context.l10n.thisNotConnectedToTheServer,
                context.l10n.deviceCapabilities(_kind().toString()),
              ].join(' '),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: TRSpacing.medium,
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
                              disabled: !link.supported(f) || _busy.contains(f.id),
                              semanticLabel: f.title,
                              onCheckedChange: (v) => _toggle(f, v),
                            ),
                          ),
                      ],
                    ),
                  if (device.computer case final computer?) _ComputerSwitch(computer: computer),
                ],
              ),
            ),
          if (device.computer case final c? when c.enabled) ...[
            // Commands for this computer are managed with every other MCP service.
            TRSettingsGroup(
              children: [
                TRNavigationRow(
                  leading: const Icon(LucideIcons.plug),
                  label: Text(context.l10n.mcpLocalLink),
                  description: Text(context.l10n.mcpLocalLinkHint),
                  onPressed: () => context.go(Routes.settingsCategory(SettingsCategory.mcp)),
                ),
              ],
            ),
            if (c.discoveryError case final error?) ErrorAlert(error),
            if (c.distributions.isNotEmpty)
              Section(
                title: 'Windows Subsystem for Linux',
                description: context.l10n.wslOnDemand,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: TRSpacing.medium,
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
                              disabled: _busy.contains(d.id),
                              onCheckedChange: (on) async {
                                setState(() {
                                  _busy.add(d.id);
                                  _error = null;
                                });
                                try {
                                  await c.setWslEnabled(d, on);
                                } catch (e) {
                                  if (mounted) setState(() => _error = '$e');
                                } finally {
                                  if (mounted) setState(() => _busy.remove(d.id));
                                }
                              },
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

class _ComputerSwitch extends StatefulWidget {
  const _ComputerSwitch({required this.computer});
  final ThisComputer computer;

  @override
  State<_ComputerSwitch> createState() => _ComputerSwitchState();
}

class _ComputerSwitchState extends State<_ComputerSwitch> {
  bool _busy = false;
  String? _error;

  Future<void> _toggle(bool value) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.computer.setEnabled(value);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.computer;
    final l = context.l10n;
    final status = switch (c.state) {
      EnvdState.running => l.requestConnected,
      EnvdState.starting => l.chatConnecting,
      EnvdState.failed => l.thisNotRunning,
      EnvdState.off => l.mcpOff,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TRSettingsGroup(
          children: [
            TRNavigationRow.staticContent(
              leading: const Icon(LucideIcons.monitor),
              label: Text(l.thisUseThisComputer),
              description: Text(
                [
                  ThisComputer.bundled ? l.computerFullAccess : l.thisThisBuildOfUnumDoesNotInclude,
                  if (c.enabled) '${c.name} · $status',
                ].join('\n'),
              ),
              trailing: TRSwitch(
                checked: c.enabled,
                disabled: !ThisComputer.bundled || _busy,
                onCheckedChange: _toggle,
                semanticLabel: l.thisUseThisComputer,
              ),
            ),
          ],
        ),
        if ((_error ?? c.error) case final message?) ErrorAlert(message),
      ],
    );
  }
}
