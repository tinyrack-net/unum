import '../product_layout.dart' show AppGap;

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
import '../session.dart';
import '../demo/demo_session.dart';
import '../live_resources.dart';
import '../loading.dart';
import '../text_roles.dart';

abstract class _EnvironmentPage extends StatefulWidget {
  const _EnvironmentPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
}

class EnvironmentsPage extends _EnvironmentPage {
  const EnvironmentsPage({required super.session, required this.onUnauthorized, super.leading, super.key});

  final VoidCallback onUnauthorized;

  @override
  State<EnvironmentsPage> createState() => _EnvironmentsPageState();
}

class EnvironmentSettingsPage extends _EnvironmentPage {
  const EnvironmentSettingsPage({
    required super.session,
    required this.id,
    this.parent = false,
    super.leading,
    super.key,
  });
  final String id;
  final bool parent;
  @override
  State<EnvironmentSettingsPage> createState() => _EnvironmentSettingsPageState();
}

abstract class _EnvironmentState<T extends _EnvironmentPage> extends State<T>
    with CommandLane, LiveResources {
  late final CoreApi _api = widget.session.api;
  List<EnvInfo>? _envs;
  String? _error;
  // Reads never lock the controls. Each change instead supersedes reads
  // already in flight so they cannot overwrite the saved state.
  int _generation = 0;
  bool get _idle => !commandBusy;
  List<OnlineDevice> _online = [];

  void _unauthorized() => widget.session.unauthorized();
  void _loaded(List<EnvInfo> envs) {}
  void _accept(List<EnvInfo> envs) => _envs = envs;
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
      setState(() => _accept(envs));
      final devices = await widget.session.queries.fetch(Queries.devices);
      if (!mounted || stale()) return false;
      setState(() => _online = devices);
      _loaded(envs);
    } on ApiException catch (e) {
      if (stale()) return false;
      if (e.unauthorized) {
        _unauthorized();
        return false;
      }
      _toast(e.message, error: true);
    }
    return true;
  }
}

class _EnvironmentsPageState extends _EnvironmentState<EnvironmentsPage> {
  @override
  void _unauthorized() => widget.onUnauthorized();
  bool _visible = true;
  bool _openedDeleteDemo = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = ModalRoute.isCurrentOf(context) != false;
    if (visible && !_visible) _refresh();
    _visible = visible;
  }

  void _create() => Routes.openChild(context, 'new');
  void _edit(EnvInfo env) => Routes.openChild(context, Uri.encodeComponent('env-${env.name}'));
  @override
  void _loaded(List<EnvInfo> envs) {
    widget.session.onScenario(context, 'env.create', _create);
    if (envs.isNotEmpty) widget.session.onScenario(context, 'env.edit', () => _edit(envs.first));
    if (widget.session case DemoSession(backend: final backend) when envs.isNotEmpty) {
      if (!_openedDeleteDemo && backend.scenario == 'env.delete') {
        _openedDeleteDemo = true;
        _edit(envs.first);
      }
    }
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
                    onPressed: () => Routes.openChild(context, SettingsCategory.thisDevice.slug),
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

class _EnvironmentSettingsPageState extends _EnvironmentState<EnvironmentSettingsPage>
    with SettingsEditorController {
  bool get _creating => widget.id == 'new';
  EnvInfo? get _current => _envs?.where((e) => 'env-${e.name}' == widget.id).firstOrNull;
  String? _name;
  String? _description;
  bool? _access;
  String? _nameBase, _descriptionBase;
  String? _saveError;
  bool _closed = false;
  bool _committing = false;
  static final _valid = RegExp(r'^[a-z0-9][a-z0-9-]{0,39}$');
  @override
  bool get saving => commandBusy;
  String get _displayName => (_name ?? _current?.displayName ?? '').trim();
  String get _details => (_description ?? _current?.description ?? '').trim();
  @override
  bool get dirty =>
      _creating ? _displayName.isNotEmpty : _name != null || _description != null || _access != null;

  // Keep only local differences. A refresh can supply the untouched half of
  // the details PUT, but must not silently overwrite a competing edit.
  void _reconcile(EnvInfo env) {
    if (_name?.trim() == env.displayName) _name = _nameBase = null;
    if (_description?.trim() == env.description) _description = _descriptionBase = null;
    if (_access == env.enabled) _access = null;
    if (!dirty) _saveError = null;
  }

  @override
  void _accept(List<EnvInfo> envs) {
    super._accept(envs);
    if (_current case final env?) _reconcile(env);
  }

  bool get _conflict =>
      (_nameBase != null && _nameBase != _current?.displayName) ||
      (_descriptionBase != null && _descriptionBase != _current?.description);

  String? get _nameError {
    final l = context.l10n;
    if (!_creating) {
      return _displayName.isEmpty || _displayName.runes.length > 80 ? l.accountInvalidName : null;
    }
    if (!_valid.hasMatch(_displayName)) return l.environmentsUseLowercaseLettersDigitsAndMax;
    return _envs?.any((e) => e.name == _displayName) == true
        ? l.environmentsAnEnvironmentWithThisNameAlreadyExists
        : null;
  }

  bool get _canSave =>
      !_closed &&
      _envs != null &&
      _nameError == null &&
      (_creating || (_current != null && !_conflict && _details.runes.length <= 1000));

  @override
  void initState() {
    super.initState();
    protect(widget.session, widget.parent ? SettingsDraft.parentEnvironment : SettingsDraft.environment);
  }

  @override
  void didUpdateWidget(EnvironmentSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.id != widget.id) {
      _name = _description = _nameBase = _descriptionBase = _saveError = null;
      _access = null;
      _closed = false;
      protect(widget.session, widget.parent ? SettingsDraft.parentEnvironment : SettingsDraft.environment);
    }
  }

  @override
  void _loaded(List<EnvInfo> envs) {
    final env = _current;
    if (env != null) widget.session.onScenario(context, 'env.delete', () => _delete(env));
  }

  OnlineDevice? _updateDevice(EnvInfo env) {
    if (env.state != 'connected' || !env.enabled) return null;
    final host = env.wsl?.parentEnv ?? env.name;
    final d = _online.where((d) => d.updateHost == host && d.updateState != null).singleOrNull;
    return d;
  }

  Future<bool> _run(Future<String?> Function() action, {bool close = false, bool commit = false}) async {
    final target = widget.id;
    var success = false;
    var refresh = false;
    await runCommand(
      () async {
        try {
          final message = await action();
          if (!mounted || widget.id != target) return;
          success = true;
          _closed = close;
          if (message != null) {
            _toast(message);
            refresh = true;
          }
        } on ApiException catch (e) {
          if (!mounted || widget.id != target) return;
          if (e.unauthorized) return _unauthorized();
          if (commit) {
            setState(() => _saveError = e.message);
          } else {
            _toast(e.message, error: true);
          }
        }
      },
      onStart: () {
        _generation++;
        _committing = commit;
        _saveError = null;
        _error = null;
      },
    );
    if (mounted && success && close) {
      releaseDraft();
      context.pop();
    } else if (refresh && mounted) {
      await _refresh();
    }
    return success;
  }

  Future<void> _save() async {
    if (!mounted || saving || !dirty || !_canSave) return;
    final result = _displayName;
    if (!_creating) {
      final env = _current!;
      final description = _details;
      final access = _access;
      final message = context.l10n.environmentSaved;
      await _run(
        () async {
          if (_name != null || _description != null) {
            final saved = await _api.setEnvDetails(env.name, result, description);
            if (!mounted || _current?.name != env.name) return null;
            // Checkpoint the successful PUT before attempting the access change.
            setState(() {
              _name = _description = _nameBase = _descriptionBase = null;
              _accept([
                for (final item in _envs!)
                  if (item.name == env.name) saved else item,
              ]);
            });
          }
          if (access != null && access != _current!.enabled) {
            await _api.setEnvEnabled(env.name, access);
          }
          return message;
        },
        close: true,
        commit: true,
      );
      return;
    }
    final l = context.l10n;
    await _run(
      () async {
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
      },
      close: true,
      commit: true,
    );
  }

  Future<bool> _delete(EnvInfo env) async {
    final l = context.l10n;
    final ok = await confirmSettingsDanger(
      context,
      title: context.l10n.environmentDisconnectTitle(env.name),
      action: context.l10n.environmentDisconnect,
      description: context.l10n.environmentDisconnectHint,
    );
    if (!ok || !mounted || dirty || _current?.name != env.name) return false;
    return _run(() async {
      await _api.deleteEnv(env.name);
      return l.environmentDisconnectDone(env.name);
    }, close: true);
  }

  Future<bool> _update(OnlineDevice device) async {
    final l = context.l10n;
    final approved = await confirmSettingsDanger(
      context,
      title: l.updateDeviceTitle(device.name),
      description: l.updateDeviceHint,
      action: l.updateInstall,
    );
    final env = _current;
    if (!mounted || !approved || env == null || _updateDevice(env)?.id != device.id) return false;
    return _run(() async {
      await _api.requestDeviceUpdate(device.id);
      return l.updateQueued;
    });
  }

  TRNavigationRow _info(String label, String value) => TRNavigationRow.staticContent(
    label: Row(
      spacing: AppGap.of(context).action,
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
    final env = _current;
    final parent = _envs?.where((e) => e.name == env?.wsl?.parentEnv).firstOrNull;
    final enabled = !saving && _envs != null;
    final nameLength = _displayName.runes.length;
    final length = _details.runes.length;
    final conflict = !_creating && env != null && _conflict;
    return SettingsPage(
      key: ValueKey(widget.id),
      leading: widget.leading,
      heading: SettingsHeading.secondary(
        _creating ? l.environmentsAddEnvironment : env?.displayName ?? l.environmentDetail,
        readingColumn: true,
      ),
      pattern: Editing(
        label: _creating ? l.environmentsAdd : l.commonSave,
        dirty: dirty,
        valid: _canSave,
        save: _save,
        busy: saving,
        showSaveProgress: _committing,
      ),
      error: !_creating && env == null && _envs != null
          ? l.commonUnavailable
          : conflict
          ? l.draftConflict
          : _saveError ?? _error,
      retry: _saveError == null && !conflict ? _refresh : null,
      children: [
        if (_creating) ...[
          if (_name == null || _nameError == null)
            AppText.support(l.environmentsUseLowercaseLettersDigitsAndMax),
          TRSettingsForm(
            children: [
              TRTextField(
                inlineValue: true,
                label: l.commonName,
                errorText: _name == null ? null : _nameError,
                autofocus: true,
                enabled: !saving,
                onChanged: (v) => setState(() {
                  _name = v;
                  _saveError = null;
                }),
                onSubmitted: (_) => _save(),
              ),
            ],
          ),
        ] else if (env != null) ...[
          TRSettingsForm(
            children: [
              TRTextField(
                label: '${l.environmentDisplayName} ($nameLength/80)',
                enabled: !saving,
                key: ValueKey(('name', _nameBase ?? env.displayName)),
                errorText: _nameError,
                initialValue: _name ?? env.displayName,
                onChanged: (v) => setState(() {
                  _nameBase ??= env.displayName;
                  _name = v;
                  _reconcile(env);
                }),
              ),
              TRTextarea(
                label: '${l.environmentDescription} ($length/1000)',
                name: l.environmentDescription,
                enabled: !saving,
                key: ValueKey(('description', _descriptionBase ?? env.description)),
                errorText: length > 1000 ? l.promptContentLimit(1000) : null,
                initialValue: _description ?? env.description,
                minLines: 3,
                onChanged: (v) => setState(() {
                  _descriptionBase ??= env.description;
                  _description = v;
                  _reconcile(env);
                }),
              ),
            ],
          ),
          TRSettingsGroup(
            children: [
              TRNavigationRow.toggle(
                label: Text(l.environmentAllowAccess),
                checked: _access ?? env.enabled,
                onChanged: enabled
                    ? (value) => setState(() {
                        _access = value;
                        _reconcile(env);
                      })
                    : null,
              ),
            ],
          ),
          TRSettingsSection(
            title: l.environmentInfo,
            child: TRSettingsGroup(
              children: [
                _info(
                  l.environmentConnection,
                  env.state == 'connected' ? l.environmentsConnected : l.environmentsDisconnected,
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
                    description: Text(parent?.displayName ?? wsl.parentEnv),
                    disclosure: parent != null,
                    onPressed: parent == null
                        ? null
                        : () => Routes.openChild(
                            context,
                            'parent/${Uri.encodeComponent('env-${parent.name}')}',
                          ),
                  ),
                  TRNavigationRow.staticContent(
                    label: Text(l.environmentDistribution),
                    description: Text(wsl.distribution),
                  ),
                  _info('WSL', wsl.version.toString()),
                ],
                if (_updateDevice(env) case final device?)
                  TRNavigationRow(
                    label: Text(l.updateInstall),
                    disclosure: false,
                    onPressed: enabled && !dirty ? () => _update(device) : null,
                  ),
              ],
            ),
          ),
          TRSettingsGroup(
            children: [
              settingsDangerRow(
                label: l.environmentDisconnect,
                busy: saving,
                dirty: dirty,
                onPressed: () => _delete(env),
              ),
            ],
          ),
        ] else if (_envs == null && _error == null)
          const LoadingRows(settings: true, widths: [.42, .56]),
      ],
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
