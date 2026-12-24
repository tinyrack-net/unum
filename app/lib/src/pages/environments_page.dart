import 'package:go_router/go_router.dart';

import '../router.dart' show Routes;
import '../command_lane.dart';
import '../action_roles.dart';
import '../queries.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'package:unum_app/src/l10n/localization.dart';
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
import '../text_roles.dart';

class EnvironmentsPage extends StatefulWidget {
  const EnvironmentsPage({required this.session, required this.onUnauthorized, this.leading, super.key});

  final AppSession session;
  final VoidCallback onUnauthorized;
  final Widget? leading;

  @override
  State<EnvironmentsPage> createState() => _EnvironmentsPageState();
}

class _EnvironmentsPageState extends State<EnvironmentsPage> with CommandLane, LiveResources {
  late final CoreApi _api = widget.session.api;
  List<EnvInfo>? _envs;
  String? _error;
  String? _activeEnv;
  // Reads never lock the controls. Each change instead supersedes reads
  // already in flight so they cannot overwrite the saved state.
  int _generation = 0;
  bool get _idle => !commandBusy;
  List<OnlineDevice> _online = [];

  VoidCallback? _updateAction(EnvInfo env) {
    if (env.state != 'connected' || !env.enabled || commandBusy) return null;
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
      if (!approved || !mounted || commandBusy) return;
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
      final devices = await widget.session.queries.fetch(Queries.devices);
      if (!mounted || stale()) return false;
      setState(() => _online = devices);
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

  Future<void> _run(String env, Future<String?> Function() action) async {
    var refresh = false;
    await runCommand(
      () async {
        try {
          final message = await action();
          if (message != null) {
            _toast(message);
            refresh = true;
          }
        } on ApiException catch (e) {
          if (!mounted) return;
          if (e.unauthorized) return widget.onUnauthorized();
          _toast(e.message, error: true);
        }
      },
      onStart: () {
        _activeEnv = env;
        _generation++;
        _error = null;
      },
      onFinish: () => _activeEnv = null,
    );
    if (refresh && mounted) await _refresh();
  }

  Future<void> _create() async {
    final result = await showTREditor<String>(
      context: context,
      builder: (_) => _CreateDialog(existing: {...?_envs?.map((e) => e.name)}),
    );
    if (result == null || !mounted) return;
    final l = context.l10n;
    await _run(result, () async {
      final created = await _api.createEnv(name: result);
      final token = created.pairingToken;
      if (mounted) {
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

  Future<void> _toggle(EnvInfo env, bool enabled) => _run(env.name, () async {
    final saved = await _api.setEnvEnabled(env.name, enabled);
    if (mounted) {
      setState(
        () => _envs = [
          for (final item in _envs!)
            if (item.name == saved.name) saved else item,
        ],
      );
    }
    return null;
  });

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
    final offerDesktop = envs?.isEmpty == true && widget.session.device.computer != null;
    final create = CollectionCreate(context.l10n.environmentsAdd, _idle ? _create : null);
    return SettingsPage(
      pattern: Collection(create: create),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.environments),
      error: _error,
      retry: _refresh,
      children: [
        if (offerDesktop)
          TRFlowColumn.group(
            children: [
              AppText.support(context.l10n.environmentDesktopHint),
              TRSettingsGroup(
                children: [
                  TRNavigationRow(
                    leading: const Icon(LucideIcons.monitor),
                    label: Text(context.l10n.thisUseThisComputer),
                    onPressed: () => context.go(Routes.settingsCategory(SettingsCategory.thisDevice)),
                  ),
                ],
              ),
            ],
          ),
        ...settingsCollection(
          items: envs,
          error: _error,
          skeleton: const LoadingRows(
            settings: true,
            disclosure: false,
            alignToControl: true,
            widths: [.42, .56],
            description: true,
            wrapMetadata: true,
            leading: Icon(LucideIcons.laptop),
            trailing: Row(
              spacing: TRLayoutGap.action,
              mainAxisSize: MainAxisSize.min,
              children: [loadingSwitch, loadingMenu],
            ),
          ),
          empty: create.empty(
            title: context.l10n.environmentsAddEnvironment,
            description: !offerDesktop
                ? context.l10n.environmentConnectHint
                : context.l10n.environmentStandaloneHint,
            leading: const Icon(LucideIcons.server),
          ),
          content: (envs) => [
            TRSettingsGroup(
              children: [
                for (final env in envs)
                  _environmentRow(
                    context,
                    env: env,
                    busy: _activeEnv == env.name,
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
      context.l10n.environmentsComputer,
    if (env.hostname != null && env.hostname != env.displayName && env.hostname != env.name) env.hostname!,
  ];

  return TRNavigationRow.staticContent(
    leading: Icon(LucideIcons.laptop, color: stateColor),
    label: Text(env.displayName),
    description: Text([meta.join(' · '), if (env.description.isNotEmpty) env.description].join('\n')),
    trailing: Row(
      spacing: TRLayoutGap.action,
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
            appearance: AppAction.auxiliary,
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
      content: TRFlowColumn.group(
        children: [
          AppText.support(l.environmentPurposeHint),
          TRSettingsForm(
            children: [
              TRTextField(
                label: '${l.environmentDisplayName} ($nameLength/80)',
                initialValue: widget.env.displayName,
                autofocus: true,
                onChanged: (v) => setState(() => name = v),
              ),
              TRTextarea(
                label: '${l.environmentDescription} ($length/1000)',
                name: l.environmentDescription,
                initialValue: widget.env.description,
                minLines: 3,
                onChanged: (v) => setState(() => description = v),
              ),
            ],
          ),
        ],
      ),

      changed: name != widget.env.displayName || description != widget.env.description,
      primaryAction: TRButton(
        intent: AppAction.commit,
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
      content: TRFlowColumn.group(
        children: [
          AppText.support(context.l10n.environmentsUseLowercaseLettersDigitsAndMax),
          TRSettingsForm(
            children: [
              TRTextField(
                inlineValue: true,
                label: context.l10n.commonName,
                controller: _name,
                errorText: _nameError,
                autofocus: true,
                onChanged: (_) => setState(() => _nameError = null),
                onEditingComplete: _name.clearComposing,
                onSubmitted: (_) => _submit(),
              ),
            ],
          ),
        ],
      ),
      fields: {_name: ''},
      primaryAction: TRButton(
        intent: AppAction.commit,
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
    final l = context.l10n;
    final command = 'ENVD_HUB_URL=$host ENVD_NAME=$env ENVD_TOKEN=$token envd';
    final title = Text(l.environmentsConnectYourComputer);
    final done = TRButton(
      intent: AppAction.commit,
      onPressed: () => Navigator.pop(context),
      child: Text(l.chatDone),
    );
    final content = TRFlowColumn.group(
      children: [
        TRAlert(
          variant: TRStatusVariant.warning,
          title: Text(l.environmentAccessTitle),
          description: Text(l.environmentsFullShell),
        ),
        TRText(l.environmentsRunThisOnTheComputerTheToken),
        CodeBlock(text: command, language: 'bash'),
      ],
    );
    if (inline) return TREditor(title: title, content: content, primaryAction: done);
    return TRDialog(title: title, content: content, actions: done);
  }
}
