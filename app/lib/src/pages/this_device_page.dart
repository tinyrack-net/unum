import 'package:agent_app/src/l10n/localization.dart';

import 'dart:io' show Platform;

import 'package:file_selector/file_selector.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../device/feature.dart';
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
          TRText(
            device.isEmpty
                ? context.l10n.thisThisAppHasNoDeviceFeaturesHere
                : context.l10n.deviceCapabilities(_kind().toString()),
            color: TRTextColor.muted,
          ),
          if (_error != null) ErrorAlert(_error!),
          if (!device.isEmpty)
            Section(
              title: defaultDeviceName(context.l10n),
              description: link.online
                  ? context.l10n.thisConnectedToTheServer
                  : context.l10n.thisNotConnectedToTheServer,
              child: Column(
                children: [
                  for (final (i, f) in link.features.indexed) ...[
                    if (i > 0) const TRSeparator(),
                    _FeatureRow(
                      feature: f,
                      enabled: link.enabled(f),
                      supported: link.supported(f),
                      busy: _busy.contains(f.id),
                      onChanged: (v) => _toggle(f, v),
                    ),
                  ],
                ],
              ),
            ),
          if (device.computer case final computer?)
            _ThisComputerSection(
              computer: computer,
              session: widget.session,
              onError: (e) => setState(() => _error = e),
            ),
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
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: TRSpacing.medium),
      child: Row(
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
      ),
    );
  }
}

/// Set up this computer as an environment: name, mode and folders. Changing
/// mode or folders restarts envd with them; they are never changed remotely.
class _ThisComputerSection extends StatefulWidget {
  const _ThisComputerSection({required this.computer, required this.session, required this.onError});

  final ThisComputer computer;
  final AppSession session;
  final ValueChanged<String?> onError;

  @override
  State<_ThisComputerSection> createState() => _ThisComputerSectionState();
}

class _ThisComputerSectionState extends State<_ThisComputerSection> {
  late final _name = TextEditingController(text: _defaultName());
  bool _readWrite = false;
  final List<String> _roots = [];
  bool _busy = false;

  static String _defaultName() {
    final host = DeviceLinkPlatform.current == 'web' ? 'computer' : Platform.localHostname;
    final clean = host.toLowerCase().replaceAll(RegExp(r'[^a-z0-9-]'), '-').replaceAll(RegExp('-+'), '-');
    final trimmed = clean.replaceAll(RegExp(r'^-|-$'), '');
    return trimmed.isEmpty ? 'my-computer' : trimmed;
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _busy = true);
    widget.onError(null);
    try {
      await action();
    } on FeatureException catch (e) {
      widget.onError(e.message);
    } catch (e) {
      widget.onError('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _pick() => getDirectoryPath(confirmButtonText: context.l10n.thisAllowThisFolder);

  @override
  Widget build(BuildContext context) {
    final c = widget.computer;
    final s = c.settings;
    if (s == null) return _setup(c);
    final colors = context.tinyrackTheme;
    final (label, variant) = switch (c.state) {
      EnvdState.running => (context.l10n.requestConnected, TRStatusVariant.success),
      EnvdState.starting => (context.l10n.chatConnecting, TRStatusVariant.info),
      EnvdState.failed => (context.l10n.thisNotRunning, TRStatusVariant.danger),
      EnvdState.off => (context.l10n.mcpOff, TRStatusVariant.neutral),
    };
    return Section(
      title: context.l10n.deviceComputerName(s.env.toString()),
      description: context.l10n.thisOnlyTheseFoldersAreOpenToThe,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.medium,
        children: [
          Row(
            spacing: TRSpacing.small,
            children: [
              TRBadge(variant: variant, child: Text(label)),
              if (c.state == EnvdState.failed && c.error != null)
                Expanded(
                  child: TRText(
                    c.error!,
                    variant: TRTextVariant.bodySm,
                    color: TRTextColor.muted,
                    truncate: true,
                  ),
                ),
            ],
          ),
          Row(
            spacing: TRSpacing.medium,
            children: [
              TRSwitch(
                checked: s.readWrite,
                disabled: _busy,
                onCheckedChange: (v) => _run(() => c.update(readWrite: v)),
                semanticLabel: context.l10n.thisAllowChangesAndCommands,
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TRText(context.l10n.thisAllowChangesAndCommands),
                    TRText(
                      context.l10n.thisOffTheAssistantCanOnlyReadFiles,
                      variant: TRTextVariant.bodySm,
                      color: TRTextColor.muted,
                    ),
                  ],
                ),
              ),
            ],
          ),
          for (final r in s.roots)
            Row(
              spacing: TRSpacing.small,
              children: [
                Icon(LucideIcons.folder, size: 18, color: colors.textMuted),
                Expanded(child: TRText(r, truncate: true)),
                TRIconButton(
                  appearance: TRAppearance.ghost,
                  onPressed: _busy || s.roots.length == 1
                      ? null
                      : () => _run(() => c.update(roots: [...s.roots]..remove(r))),
                  icon: const Icon(LucideIcons.x),
                  label: context.l10n.deviceRemoveFolder(r.toString()),
                ),
              ],
            ),
          Wrap(
            spacing: TRSpacing.small,
            runSpacing: TRSpacing.small,
            children: [
              TRButton(
                appearance: TRAppearance.outline,
                leading: const Icon(LucideIcons.folderPlus),
                onPressed: _busy
                    ? null
                    : () async {
                        final dir = await _pick();
                        if (dir != null && !s.roots.contains(dir)) {
                          await _run(() => c.update(roots: [...s.roots, dir]));
                        }
                      },
                child: Text(context.l10n.thisAddFolder),
              ),
              TRButton(
                appearance: TRAppearance.ghost,
                intent: TRIntent.danger,
                onPressed: _busy
                    ? null
                    : () => _run(() async {
                        await c.unregister();
                        final f = widget.session.device.link.features
                            .where((f) => f.id == 'this_computer')
                            .firstOrNull;
                        if (f != null) await widget.session.device.link.set(f, false);
                      }),
                child: Text(context.l10n.thisRemoveThisComputer),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _setup(ThisComputer c) {
    return Section(
      title: context.l10n.thisSetUpThisComputer,
      description: context.l10n.thisChooseANameAndTheFoldersThe,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.medium,
        children: [
          TRTextField(
            label: context.l10n.commonName,
            controller: _name,
            helperText: context.l10n.skillsLowercaseLettersDigitsAndDashes,
          ),
          Row(
            spacing: TRSpacing.medium,
            children: [
              TRSwitch(
                checked: _readWrite,
                onCheckedChange: (v) => setState(() => _readWrite = v),
                semanticLabel: context.l10n.thisAllowChangesAndCommands,
              ),
              Expanded(child: TRText(context.l10n.thisAllowChangesAndCommands)),
            ],
          ),
          for (final r in _roots)
            Row(
              spacing: TRSpacing.small,
              children: [
                const Icon(LucideIcons.folder, size: 18),
                Expanded(child: TRText(r, truncate: true)),
                TRIconButton(
                  appearance: TRAppearance.ghost,
                  onPressed: () => setState(() => _roots.remove(r)),
                  icon: const Icon(LucideIcons.x),
                  label: context.l10n.deviceRemoveFolder(r.toString()),
                ),
              ],
            ),
          Wrap(
            spacing: TRSpacing.small,
            runSpacing: TRSpacing.small,
            children: [
              TRButton(
                appearance: TRAppearance.outline,
                leading: const Icon(LucideIcons.folderPlus),
                onPressed: () async {
                  final dir = await _pick();
                  if (dir != null && !_roots.contains(dir)) setState(() => _roots.add(dir));
                },
                child: Text(context.l10n.thisAddFolder),
              ),
              TRButton(
                intent: TRIntent.primary,
                loading: _busy,
                onPressed: _busy || _roots.isEmpty
                    ? null
                    : () => _run(() async {
                        await c.register(
                          name: _name.text.trim(),
                          readWrite: _readWrite,
                          roots: List.of(_roots),
                        );
                        final f = widget.session.device.link.features
                            .where((f) => f.id == 'this_computer')
                            .firstOrNull;
                        if (f != null) await widget.session.device.link.set(f, true);
                      }),
                child: Text(context.l10n.thisUseThisComputer),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
