import 'package:unum_app/src/l10n/localization.dart';

import 'dart:io' show Platform;

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../device/feature.dart';
import 'local_server_settings.dart';
import 'local_mcp.dart';
import '../device/this_computer.dart';
import '../session.dart';
import '../settings.dart';
import '../widgets.dart';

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
      builder: (context, _) => PageBody(
        header: TRPaneHeader(
          leading: widget.leading,
          title: Text(context.l10n.settingsThisDevice),
          contentMaxWidth: pageMaxWidth,
        ),
        children: [
          const LanguagePicker(),
          ValueListenableBuilder<bool>(
            valueListenable: widget.session.groupTools,
            builder: (context, checked, _) => Section(
              title: context.l10n.chatGroupTools,
              description: context.l10n.chatGroupHint,
              trailing: TRSwitch(
                semanticLabel: context.l10n.chatGroupTools,
                checked: checked,
                onCheckedChange: widget.session.setGroupTools,
              ),
            ),
          ),
          if (widget.session.config?.local == true) LocalServerSettings(session: widget.session),
          TRText(
            device.isEmpty
                ? context.l10n.thisThisAppHasNoDeviceFeaturesHere
                : context.l10n.deviceCapabilities(_kind().toString()),
            color: TRTextColor.muted,
          ),
          if (_error != null) ErrorAlert(_error!),
          if (!device.isEmpty)
            Section.list(
              title: defaultDeviceName(context.l10n),
              description: link.online
                  ? context.l10n.thisConnectedToTheServer
                  : context.l10n.thisNotConnectedToTheServer,
              children: [
                for (final f in link.features)
                  _FeatureRow(
                    feature: f,
                    enabled: link.enabled(f),
                    supported: link.supported(f),
                    busy: _busy.contains(f.id),
                    onChanged: (v) => _toggle(f, v),
                  ),
                if (device.computer case final computer?) _ComputerSwitch(computer: computer),
              ],
            ),
          if (device.computer case final c? when c.enabled) ...[
            LocalMcpSection(computer: c, name: c.name!),
            for (final d in c.distributions)
              if (c.wslEnabled(d.id))
                LocalMcpSection(key: ValueKey(d.id), computer: c, name: d.name, id: d.id),
            if (c.discoveryError case final error?) ErrorAlert(error),
            if (c.distributions.isNotEmpty)
              Section.list(
                title: 'Windows Subsystem for Linux',
                description: context.l10n.wslOnDemand,
                children: [
                  for (final d in c.distributions)
                    Builder(
                      builder: (context) {
                        final status = switch (c.wslState(d.id)) {
                          EnvdState.running => context.l10n.requestConnected,
                          EnvdState.starting => context.l10n.chatConnecting,
                          EnvdState.failed => context.l10n.thisNotRunning,
                          EnvdState.off =>
                            c.wslEnabled(d.id) ? context.l10n.chatConnecting : context.l10n.mcpOff,
                        };
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              spacing: TRSpacing.medium,
                              children: [
                                Icon(LucideIcons.terminal, color: context.tinyrackTheme.textMuted),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    spacing: TRSpacing.extraSmall,
                                    children: [
                                      TRText(d.name),
                                      TRText(
                                        'WSL ${d.version} · $status',
                                        variant: TRTextVariant.bodySm,
                                        color: TRTextColor.muted,
                                      ),
                                    ],
                                  ),
                                ),
                                TRSwitch(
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
                              ],
                            ),
                            if (c.wslError(d.id) case final message?) ErrorAlert(message),
                          ],
                        );
                      },
                    ),
                ],
              ),
          ],
        ],
      ),
    );
  }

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

class _FeatureRow extends StatelessWidget {
  const _FeatureRow({
    required this.feature,
    required this.enabled,
    required this.supported,
    required this.busy,
    required this.onChanged,
  });

  final PlatformFeature feature;
  final bool enabled;
  final bool supported;
  final bool busy;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    return Row(
      spacing: TRSpacing.medium,
      children: [
        Icon(feature.icon, color: colors.textMuted),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: TRSpacing.extraSmall,
            children: [
              TRText(feature.title),
              TRText(
                supported
                    ? feature.description
                    : (feature.unsupportedReason ?? context.l10n.thisNotAvailableOnThisDevice),
                variant: TRTextVariant.bodySm,
                color: TRTextColor.muted,
              ),
            ],
          ),
        ),
        if (busy)
          const TRSpinner()
        else
          TRSwitch(
            checked: enabled,
            disabled: !supported,
            onCheckedChange: onChanged,
            semanticLabel: feature.title,
          ),
      ],
    );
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
        Row(
          spacing: TRSpacing.medium,
          children: [
            Icon(LucideIcons.monitor, color: context.tinyrackTheme.textMuted),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: TRSpacing.extraSmall,
                children: [
                  TRText(l.thisUseThisComputer),
                  TRText(
                    ThisComputer.bundled ? l.computerFullAccess : l.thisThisBuildOfUnumDoesNotInclude,
                    variant: TRTextVariant.bodySm,
                    color: TRTextColor.muted,
                  ),
                  if (c.enabled) TRText('${c.name} · $status', variant: TRTextVariant.bodySm),
                ],
              ),
            ),
            TRSwitch(
              checked: c.enabled,
              disabled: !ThisComputer.bundled || _busy,
              onCheckedChange: _toggle,
              semanticLabel: l.thisUseThisComputer,
            ),
          ],
        ),
        if ((_error ?? c.error) case final message?) ErrorAlert(message),
      ],
    );
  }
}
