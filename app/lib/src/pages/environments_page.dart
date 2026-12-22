import '../queries.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'package:unum_app/src/l10n/localization.dart';
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
import '../core_client.dart';
import '../editor.dart';
import '../session.dart';
import '../demo/demo_session.dart';
import '../live_resources.dart';
import '../loading.dart';

class EnvironmentsPage extends StatefulWidget {
  const EnvironmentsPage({required this.session, required this.onUnauthorized, this.leading, super.key});

  final AppSession session;
  final VoidCallback onUnauthorized;
  final Widget? leading;

  @override
  State<EnvironmentsPage> createState() => _EnvironmentsPageState();
}

class _EnvironmentsPageState extends State<EnvironmentsPage> with LiveResources {
  late final CoreApi _api = widget.session.api;
  List<EnvInfo>? _envs;
  String? _error;
  String? _busy;
  // Reads never lock the controls. Each change instead supersedes reads
  // already in flight so they cannot overwrite the saved state.
  int _generation = 0;
  bool get _idle => _busy == null;
  List<OnlineDevice> _online = [];

  VoidCallback? _updateAction(EnvInfo env) {
    if (env.provider != 'node' || env.state != 'connected' || !env.enabled || _busy != null) return null;
    final host = env.wsl?.parentEnv ?? env.name;
    final d = _online.where((d) => d.updateHost == host && d.updateState != null).singleOrNull;
    if (d == null) return null;
    return () async {
      final l = context.l10n;
      final approved = await confirmSettingsDanger(
        context,
        title: l.updateDeviceTitle(d.name),
        description: l.updateDeviceHint,
        action: l.updateInstall,
      );
      if (!approved || !mounted || _busy != null) return;
      await _run(env.name, () async {
        await _api.requestDeviceUpdate(d.id);
        return l.updateQueued;
      });
    };
  }

  @override
  void initState() {
    super.initState();
    _envs = widget.session.queries.peek(Queries.envs);
    _online = widget.session.queries.peek(Queries.devices) ?? [];
    watchResources(widget.session, {'envs', 'sessions'}, () async {
      if (!_idle || !await _refresh() || _error != null) throw const RetryResource();
    });
    _refresh();
  }

  void _toast(String message, {bool error = false}) {
    if (!mounted) return;
    setState(() => _error = error ? message : null);
    if (!error) {
      TRToast.show(context, message: message, variant: TRStatusVariant.success);
    }
  }

  /// Returns false when a later read or change superseded this one.
  Future<bool> _refresh() async {
    if (!mounted || !_idle) return false;
    final generation = ++_generation;
    bool stale() => !mounted || generation != _generation;
    setState(() => _error = null);
    try {
      final envs = await widget.session.fetchEnvironments();
      if (stale()) return false;
      setState(() => _envs = envs);
      await _loadHosts();
      if (!mounted || stale()) return false;
      widget.session.onScenario(context, 'env.create', _create);
      if (envs.isNotEmpty) {
        widget.session.onScenario(context, 'env.edit', () => _edit(envs.first));
        widget.session.onScenario(context, 'env.delete', () => _delete(envs.first));
      }
    } on ApiException catch (e) {
      if (stale()) return false;
      if (e.unauthorized) {
        widget.onUnauthorized();
        return false;
      }
      _toast(e.message, error: true);
    }
    return true;
  }

  void _begin(String env) => setState(() {
    _busy = env;
    _generation++;
    _error = null;
  });

  Future<void> _loadHosts() async {
    try {
      final devices = await widget.session.queries.fetch(Queries.devices);
      if (mounted) setState(() => _online = devices);
    } on ApiException {
      if (mounted) setState(() => _online = []);
    }
  }

  Future<void> _run(String env, Future<String> Function() action) async {
    if (!_idle) return;
    _begin(env);
    try {
      _toast(await action());
    } on ApiException catch (e) {
      if (e.unauthorized) return widget.onUnauthorized();
      _toast(e.message, error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
    if (mounted && _error == null) await _refresh();
  }

  Future<void> _create() async {
    final result = await showTREditor<String>(
      context: context,
      builder: (_) => _CreateDialog(existing: {...?_envs?.map((e) => e.name)}),
    );
    if (result == null || !mounted) return;
    final l = context.l10n;
    await _run(result, () async {
      final created = await _api.createEnv(name: result, provider: 'node');
      final token = created.pairingToken;
      if (token != null && mounted) {
        final host = CoreConfig.normalize(widget.session.config!.baseUrl).replaceFirst('http', 'ws');
        await showTRViewer<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _PairingDialog(inline: true, env: result, token: token, host: host),
          wideBuilder: (_) => _PairingDialog(env: result, token: token, host: host),
        );
      }
      return l.environmentRegistered(result);
    });
  }

  Future<void> _edit(EnvInfo env) async {
    final details = await showTREditor<(String, String)>(
      context: context,
      builder: (_) => _EditEnvironment(env),
    );
    if (details == null || !mounted) return;
    final message = context.l10n.environmentSaved;
    await _run(env.name, () async {
      await _api.setEnvDetails(env.name, details.$1, details.$2);
      return message;
    });
  }

  Future<void> _toggle(EnvInfo env, bool enabled) async {
    if (!_idle) return;
    _begin(env.name);
    try {
      final saved = await _api.setEnvEnabled(env.name, enabled);
      if (mounted) {
        setState(
          () => _envs = [
            for (final item in _envs!)
              if (item.name == saved.name) saved else item,
          ],
        );
      }
    } on ApiException catch (e) {
      if (e.unauthorized) return widget.onUnauthorized();
      if (mounted) _toast(e.message, error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _delete(EnvInfo env) async {
    final l = context.l10n;
    final ok = await confirmSettingsDanger(
      context,
      title: context.l10n.environmentDisconnectTitle(env.name),
      action: context.l10n.environmentDisconnect,
      description: context.l10n.environmentDisconnectHint,
    );
    if (ok != true || !mounted) return;
    await _run(env.name, () async {
      await _api.deleteEnv(env.name);
      return l.environmentDisconnectDone(env.name);
    });
  }

  @override
  Widget build(BuildContext context) {
    final envs = _envs;
    return SettingsPage(
      pattern: Collection(create: (label: context.l10n.environmentsAdd, invoke: _idle ? _create : null)),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.environments),
      error: _error,
      retry: _refresh,
      children: [
        ...settingsCollection(
          items: envs,
          error: _error,
          skeleton: const LoadingRows(
            settings: true,
            widths: [.42, .56],
            description: true,
            leading: Icon(LucideIcons.laptop),
            trailing: Row(
              spacing: TRSpacing.small,
              mainAxisSize: MainAxisSize.min,
              children: [loadingSwitch, loadingMenu],
            ),
          ),
          empty: SettingsEmptyState.action(
            context.l10n.environmentEmpty,
            description: context.l10n.environmentConnectHint,
            leading: const Icon(LucideIcons.server),
            onPressed: _idle ? _create : null,
          ),
          content: (envs) => [
            TRSettingsGroup(
              children: [
                for (final env in envs)
                  _environmentRow(
                    context,
                    env: env,
                    busy: _busy == env.name,
                    onToggle: _idle ? (v) => _toggle(env, v) : null,
                    onEdit: _idle ? () => _edit(env) : null,
                    onUpdate: _updateAction(env),
                    onDelete: _idle ? () => _delete(env) : null,
                  ),
              ],
            ),
          ],
        ),
      ],
    );
  }
}

TRNavigationRow _environmentRow(
  BuildContext context, {
  required EnvInfo env,
  required bool busy,
  required ValueChanged<bool>? onToggle,
  required VoidCallback? onEdit,
  required VoidCallback? onUpdate,
  required VoidCallback? onDelete,
}) {
  final colors = context.tinyrackTheme;
  final isNode = env.provider == 'node';
  final (stateColor, stateLabel) = switch (env.state) {
    'connected' => (colors.successForeground, context.l10n.environmentsConnected),
    _ => (colors.textMuted, context.l10n.environmentsDisconnected),
  };
  final meta = <String>[
    stateLabel,
    if (!env.enabled) context.l10n.agentsDisabled,
    if (env.displayName != env.name) env.name,
    if (env.wsl case final wsl?)
      'WSL ${wsl.version} · ${wsl.parentEnv}'
    else
      isNode ? context.l10n.environmentsComputer : context.l10n.environmentsSandbox,
    if (env.hostname != null && isNode && env.hostname != env.displayName && env.hostname != env.name)
      env.hostname!,
  ];

  return TRNavigationRow.staticContent(
    leading: Icon(isNode ? LucideIcons.laptop : LucideIcons.box, color: stateColor),
    label: Text(env.displayName),
    description: Text([meta.join(' · '), if (env.description.isNotEmpty) env.description].join('\n')),
    trailing: Row(
      spacing: TRSpacing.small,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          container: true,
          child: TRSwitch(
            semanticLabel: env.displayName,
            checked: env.enabled,
            disabled: onToggle == null,
            onCheckedChange: onToggle,
          ),
        ),
        if (busy)
          TRIconButton(
            appearance: TRAppearance.ghost,
            icon: const Icon(LucideIcons.ellipsis),
            label: context.l10n.environmentActions(env.displayName),
            loading: true,
            loadingLabel: context.l10n.homeLoadingPage,
            onPressed: null,
          )
        else
          TRMenu.icon(
            icon: const Icon(LucideIcons.ellipsis),
            label: context.l10n.environmentActions(env.displayName),
            menuChildren: [
              TRMenuItem(
                leadingIcon: const Icon(LucideIcons.pencil),
                onPressed: onEdit,
                child: Text(context.l10n.commonEdit),
              ),
              if (onUpdate != null)
                TRMenuItem(
                  leadingIcon: const Icon(LucideIcons.download),
                  onPressed: onUpdate,
                  child: Text(context.l10n.updateInstall),
                ),
              TRMenuItem(
                leadingIcon: const Icon(LucideIcons.unlink),
                onPressed: onDelete,
                child: Text(context.l10n.environmentDisconnect),
              ),
            ],
          ),
      ],
    ),
  );
}

class _EditEnvironment extends StatefulWidget {
  const _EditEnvironment(this.env);
  final EnvInfo env;

  @override
  State<_EditEnvironment> createState() => _EditEnvironmentState();
}

class _EditEnvironmentState extends State<_EditEnvironment> {
  late String name = widget.env.displayName;
  late String description = widget.env.description;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final nameLength = name.trim().runes.length;
    final length = description.trim().runes.length;
    final valid = nameLength > 0 && nameLength <= 80 && length <= 1000;
    return AppEditor(
      title: Text(l.environmentEdit),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.medium,
        children: [
          TRText(l.environmentPurposeHint, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
          TRSettingsForm(
            children: [
              TRTextField(
                label: '${l.environmentDisplayName} ($nameLength/80)',
                initialValue: widget.env.displayName,
                autofocus: true,
                onChanged: (v) => setState(() => name = v),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TRText('${l.environmentDescription} ($length/1000)', variant: TRTextVariant.label),
                  TRTextarea(
                    name: l.environmentDescription,
                    initialValue: widget.env.description,
                    minLines: 3,
                    onChanged: (v) => setState(() => description = v),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),

      changed: name != widget.env.displayName || description != widget.env.description,
      primaryAction: TRButton(
        intent: TRIntent.primary,
        onPressed:
            valid && (name.trim() != widget.env.displayName || description.trim() != widget.env.description)
            ? () => Navigator.pop(context, (name.trim(), description.trim()))
            : null,
        child: Text(l.commonSave),
      ),
    );
  }
}

class _CreateDialog extends StatefulWidget {
  const _CreateDialog({required this.existing});
  final Set<String> existing;

  @override
  State<_CreateDialog> createState() => _CreateDialogState();
}

class _CreateDialogState extends State<_CreateDialog> {
  final _name = TextEditingController();
  String? _nameError;

  static final _valid = RegExp(r'^[a-z0-9][a-z0-9-]{0,39}$');

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    final error = !_valid.hasMatch(name)
        ? context.l10n.environmentsUseLowercaseLettersDigitsAndMax
        : widget.existing.contains(name)
        ? context.l10n.environmentsAnEnvironmentWithThisNameAlreadyExists
        : null;
    if (error != null) {
      setState(() => _nameError = error);
      return;
    }
    Navigator.pop(context, name);
  }

  @override
  Widget build(BuildContext context) {
    return AppEditor(
      title: Text(context.l10n.environmentsAddEnvironment),
      content: TRSettingsForm(
        children: [
          TRTextField(
            label: context.l10n.commonName,
            controller: _name,
            errorText: _nameError,
            helperText: context.l10n.environmentsUseLowercaseLettersDigitsAndMax,
            autofocus: true,
            onChanged: (_) => setState(() => _nameError = null),
            onEditingComplete: _name.clearComposing,
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      fields: {_name: ''},
      primaryAction: TRButton(
        intent: TRIntent.primary,
        onPressed: _submit,
        child: Text(context.l10n.environmentsAdd),
      ),
    );
  }
}

class _PairingDialog extends StatelessWidget {
  final bool inline;
  const _PairingDialog({this.inline = false, required this.env, required this.token, required this.host});

  final String env;
  final String token;
  final String host;

  @override
  Widget build(BuildContext context) {
    final command = 'ENVD_HUB_URL=$host ENVD_NAME=$env ENVD_TOKEN=$token envd';
    final title = Text(context.l10n.environmentsConnectYourComputer);
    final done = TRButton(
      intent: TRIntent.primary,
      onPressed: () => Navigator.pop(context),
      child: Text(context.l10n.chatDone),
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: TRSpacing.medium,
      children: [
        TRText(context.l10n.environmentsRunThisOnTheComputerTheToken),
        CodeBlock(text: command, language: 'bash'),
        TRText(context.l10n.environmentsFullShell, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
      ],
    );
    if (inline) return TREditor(title: title, content: content, primaryAction: done);
    return TRDialog(
      title: title,
      content: content,
      actions: Wrap(
        spacing: TRSpacing.small,
        children: [
          TRButton(
            appearance: TRAppearance.outline,
            onPressed: () => Clipboard.setData(ClipboardData(text: command)),
            leading: const Icon(LucideIcons.copy),
            child: Text(context.l10n.commonCopy),
          ),
          done,
        ],
      ),
    );
  }
}
