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
  final _changes = ValueNotifier<int>(0);

  @override
  void dispose() {
    _changes.dispose();
    super.dispose();
  }

  // Reads never lock the controls. Each change instead supersedes reads
  // already in flight so they cannot overwrite the saved state.
  int _generation = 0;
  bool get _idle => !commandBusy;
  List<OnlineDevice> _online = [];

  OnlineDevice? _updateDevice(EnvInfo env) {
    if (env.state != 'connected' || !env.enabled || commandBusy) return null;
    final host = env.wsl?.parentEnv ?? env.name;
    final d = _online.where((d) => d.updateHost == host && d.updateState != null).singleOrNull;
    return d;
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
      _changes.value++;
      final devices = await widget.session.queries.fetch(Queries.devices);
      if (!mounted || stale()) return false;
      setState(() => _online = devices);
      _changes.value++;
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

  Future<bool> _run(Future<String?> Function() action) async {
    var success = false;
    var refresh = false;
    await runCommand(
      () async {
        try {
          final message = await action();
          success = true;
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
        _generation++;
        _error = null;
      },
    );
    if (refresh && mounted) await _refresh();
    return success;
  }

  Future<void> _create() async {
    final result = await showTREditor<String>(
      context: context,
      builder: (_) => _CreateDialog(existing: {...?_envs?.map((e) => e.name)}),
    );
    if (result == null || !mounted) return;
    final l = context.l10n;
    await _run(() async {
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
    await showTREditor<void>(
      context: context,
      builder: (_) => ValueListenableBuilder<int>(
        valueListenable: _changes,
        builder: (context, _, _) {
          final current = _envs?.where((e) => e.name == env.name).firstOrNull;
          final parent = _envs?.where((e) => e.name == current?.wsl?.parentEnv).firstOrNull;
          return _EnvironmentDetail(
            env: current ?? env,
            available: current != null,
            parent: parent,
            open: _edit,
            device: current == null ? null : _updateDevice(current),
            error: () => _error,
            toggle: (value) => _toggle(env, value),
            save: (name, description) => _run(() async {
              final message = context.l10n.environmentSaved;
              await _api.setEnvDetails(env.name, name, description);
              return message;
            }),
            update: (device) => _run(() async {
              final message = context.l10n.updateQueued;
              await _api.requestDeviceUpdate(device.id);
              return message;
            }),
            disconnect: () => _delete(env, from: context),
          );
        },
      ),
    );
  }

  Future<bool> _toggle(EnvInfo env, bool enabled) => _run(() async {
    final saved = await _api.setEnvEnabled(env.name, enabled);
    if (mounted) {
      setState(
        () => _envs = [
          for (final item in _envs!)
            if (item.name == saved.name) saved else item,
        ],
      );
    }
    if (mounted) _changes.value++;
    return null;
  });

  Future<bool> _delete(EnvInfo env, {BuildContext? from}) async {
    final l = context.l10n;
    final ok = await confirmSettingsDanger(
      from ?? context,
      title: context.l10n.environmentDisconnectTitle(env.name),
      action: context.l10n.environmentDisconnect,
      description: context.l10n.environmentDisconnectHint,
    );
    if (ok != true || !mounted) return false;
    return _run(() async {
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
          skeleton: const LoadingRows(settings: true, widths: [.42, .56], leading: Icon(LucideIcons.laptop)),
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
                for (final env in envs) _environmentRow(context, env, _idle ? () => _edit(env) : null),
              ],
            ),
          ],
        ),
      ],
    );
  }
}

TRNavigationRow _environmentRow(BuildContext context, EnvInfo env, VoidCallback? open) {
  final l = context.l10n;
  final colors = context.tinyrackTheme;
  final connected = env.state == 'connected';
  final state = connected ? l.environmentsConnected : l.environmentsDisconnected;
  final status = !env.enabled
      ? l.environmentAccessOff
      : connected
      ? null
      : state;
  final stacked =
      TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width) == TRAdaptiveWidthClass.compact ||
      MediaQuery.textScalerOf(context).scale(TRTypography.labelSize) > TRTypography.labelSize;
  return TRNavigationRow(
    leading: Icon(
      env.wsl == null ? LucideIcons.laptop : LucideIcons.terminal,
      color: connected ? colors.successForeground : colors.textMuted,
      semanticLabel: connected || !env.enabled ? state : null,
    ),
    label: Text(env.displayName, maxLines: 1, overflow: TextOverflow.ellipsis),
    description: stacked && status != null ? Text(status) : null,
    trailing: stacked || status == null ? null : AppText.support(status, maxLines: 1),
    onPressed: open,
  );
}

class _EnvironmentDetail extends StatefulWidget {
  const _EnvironmentDetail({
    required this.env,
    required this.available,
    required this.parent,
    required this.open,
    required this.device,
    required this.error,
    required this.toggle,
    required this.save,
    required this.update,
    required this.disconnect,
  });
  final EnvInfo env;
  final bool available;
  final EnvInfo? parent;
  final OnlineDevice? device;
  final Future<void> Function(EnvInfo) open;
  final String? Function() error;
  final Future<bool> Function(bool) toggle;
  final Future<bool> Function(String, String) save;
  final Future<bool> Function(OnlineDevice) update;
  final Future<bool> Function() disconnect;

  @override
  State<_EnvironmentDetail> createState() => _EnvironmentDetailState();
}

class _EnvironmentDetailState extends State<_EnvironmentDetail> with CommandLane {
  late final original = widget.env;
  late String name = original.displayName;
  late String description = original.description;
  String? error;

  Future<void> _perform(Future<bool> Function() action, {bool close = false}) async {
    await runCommand(() async {
      final done = await action();
      if (!mounted) return;
      if (!done) error = widget.error();
      if (done && close && ModalRoute.isCurrentOf(context) == true) Navigator.pop(context);
    }, onStart: () => error = null);
  }

  Future<bool> _update(OnlineDevice device) async {
    final l = context.l10n;
    final approved = await confirmSettingsDanger(
      context,
      title: l.updateDeviceTitle(device.name),
      description: l.updateDeviceHint,
      action: l.updateInstall,
    );
    if (!mounted || !approved || widget.device?.id != device.id) return false;
    return widget.update(device);
  }

  TRNavigationRow _info(String label, String value) => TRNavigationRow.staticContent(
    label: Row(
      spacing: TRLayoutGap.action,
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Flexible(child: Text(label)),
        Expanded(flex: 2, child: AppText.secondary(value, align: TRTextAlign.end)),
      ],
    ),
  );

  String? _known(String? value) {
    final text = value?.trim();
    return text == null || text.isEmpty || text.toLowerCase() == 'unknown' ? null : text;
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final env = widget.env;
    final dirty = name.trim() != original.displayName || description.trim() != original.description;
    final enabled = widget.available && !commandBusy;
    final nameLength = name.trim().runes.length;
    final length = description.trim().runes.length;
    final valid = nameLength > 0 && nameLength <= 80 && length <= 1000;
    return AppEditor(
      title: Text(l.environmentDetail),
      busy: commandBusy,
      changed: dirty,
      content: TRFlowColumn.pageGroups(
        children: [
          if (error case final message?) SettingsErrorState(message),
          TRSettingsGroup(
            children: [
              TRNavigationRow.toggle(
                label: Text(l.environmentAllowAccess),
                checked: env.enabled,
                onChanged: enabled ? (value) => _perform(() => widget.toggle(value)) : null,
              ),
            ],
          ),
          TRSettingsForm(
            children: [
              TRTextField(
                label: '${l.environmentDisplayName} ($nameLength/80)',
                initialValue: original.displayName,
                onChanged: (v) => setState(() => name = v),
              ),
              TRTextarea(
                label: '${l.environmentDescription} ($length/1000)',
                name: l.environmentDescription,
                initialValue: original.description,
                minLines: 3,
                onChanged: (v) => setState(() => description = v),
              ),
            ],
          ),
          TRSettingsSection(
            title: l.environmentInfo,
            child: TRSettingsGroup(
              children: [
                _info(
                  l.environmentConnection,
                  widget.available && env.state == 'connected'
                      ? l.environmentsConnected
                      : l.environmentsDisconnected,
                ),
                _info(l.environmentId, env.name),
                _info(l.environmentType, env.wsl == null ? l.environmentsComputer : 'WSL'),
                if (_known(env.os) case final os?)
                  _info(l.environmentOs, switch (os) {
                    'macos' => 'macOS',
                    'windows' => 'Windows',
                    'linux' => 'Linux',
                    _ => os,
                  }),
                if (_known(env.hostname) case final host?) _info(l.environmentHostname, host),
                if (env.wsl case final wsl?) ...[
                  TRNavigationRow(
                    label: Text(l.environmentParent),
                    description: Text(widget.parent?.displayName ?? wsl.parentEnv),
                    disclosure: widget.parent != null,
                    onPressed: widget.parent == null ? null : () => widget.open(widget.parent!),
                  ),
                  TRNavigationRow.staticContent(
                    label: Text(l.environmentDistribution),
                    description: Text(wsl.distribution),
                  ),
                  _info('WSL', wsl.version.toString()),
                ],
                if (widget.device case final device?)
                  TRNavigationRow(
                    label: Text(l.updateInstall),
                    disclosure: false,
                    onPressed: enabled && !dirty ? () => _perform(() => _update(device), close: true) : null,
                  ),
              ],
            ),
          ),
          TRSettingsGroup(
            children: [
              TRNavigationRow(
                label: AppText.destructive(l.environmentDisconnect),
                disclosure: false,
                onPressed: enabled && !dirty ? () => _perform(widget.disconnect, close: true) : null,
              ),
            ],
          ),
        ],
      ),
      primaryAction: TRButton(
        intent: AppAction.commit,
        onPressed: enabled && valid && dirty
            ? () => _perform(() => widget.save(name.trim(), description.trim()), close: true)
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
