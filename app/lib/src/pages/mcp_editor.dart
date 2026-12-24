import '../action_roles.dart';
import '../command_lane.dart';

import 'dart:async';

import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';

import '../core_client.dart';
import '../demo/demo_session.dart';
import '../loading.dart';
import '../mcp_connect.dart';
import '../mcp_entries.dart';
import '../queries.dart';
import '../router.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart' show Section;
import 'settings_page.dart' show SettingsCategory;

const _remote = 'remote';

/// Adds a service or edits a command saved in an environment (`id` is `<env>~<name>`).
class McpEditor extends StatefulWidget {
  const McpEditor({required this.session, this.id, this.leading, super.key});
  final AppSession session;
  final String? id;
  final Widget? leading;
  @override
  State<McpEditor> createState() => _McpEditorState();
}

class _McpEditorState extends State<McpEditor> with CommandLane, SettingsEditorController {
  CoreApi get _api => widget.session.api;
  late final (String, String)? _editing = widget.id == null ? null : McpEntry.parseId(widget.id!);

  List<EnvInfo>? _envs;
  String? _location;
  String _pastedText = '';

  /// The last name filled in from the paste box; typed names are kept.
  String _suggested = '';
  final _paste = TextEditingController();
  final _name = TextEditingController();
  final _url = TextEditingController();
  final _command = TextEditingController();
  final _cwd = TextEditingController();
  final _token = TextEditingController();
  final _header = TextEditingController(text: 'Authorization');
  final _scheme = TextEditingController(text: 'Bearer {token}');
  List<List<String>> _args = [];
  List<List<String>> _env = [];
  bool _localUrl = false;
  bool? _disabled;
  String _auth = 'oauth';
  bool _advanced = false;

  /// Several pasted `mcpServers` entries; saved together.
  Map<String, Map<String, dynamic>>? _batch;
  final _picked = <String>{};
  bool _pasteInvalid = false;

  bool _loading = true;
  String? _loadError;
  String? _error, _errorDetail;
  McpField? _errorField;
  bool _failedTest = false;
  Set<int> _badVariables = {};
  String _initial = '';
  final _fields = {for (final field in McpField.values) field: GlobalKey()};
  final _result = GlobalKey();

  void _revealError() {
    if (_error == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _error == null || ModalRoute.isCurrentOf(context) == false) return;
      // Test failures have details and recovery actions below the form.
      final field = _errorDetail == null ? _fields[_errorField]?.currentContext : null;
      final target = field ?? _result.currentContext;
      if (target != null) Scrollable.ensureVisible(target, alignment: .5);
    });
  }

  @override
  bool get saving => commandBusy;
  @override
  bool get dirty => _snapshot != _initial;

  String get _snapshot => [
    _location,
    _paste.text,
    _name.text,
    _url.text,
    _command.text,
    _cwd.text,
    _token.text,
    _header.text,
    _scheme.text,
    _args,
    _env,
    _auth,
    _picked,
  ].join('\u0000');

  bool get _isRemote => _location == _remote;
  String? get _envName => _location?.startsWith('env:') == true ? _location!.substring(4) : null;
  EnvInfo? get _target => _envs?.where((e) => e.name == _envName).firstOrNull;

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.mcp);
    for (final c in [_paste, _name, _url, _command, _cwd, _token, _header, _scheme]) {
      c.addListener(_changed);
    }
    _load();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _token
      ..removeListener(_changed)
      ..clear();
    for (final c in [_paste, _name, _url, _command, _cwd, _token, _header, _scheme]) {
      c.dispose();
    }
    super.dispose();
  }

  /// Why an environment cannot hold commands right now, or null.
  String? _unavailable(EnvInfo e) {
    final l = context.l10n;
    if (!e.enabled) return l.mcpEnvTurnedOff;
    if (e.state != 'connected') return l.projectOffline;
    if (!e.mcpConfig) return l.mcpEnvNeedsUpdate;
    return null;
  }

  Future<void> _load() async {
    final session = widget.session;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final envs = await session.queries.fetch(Queries.envs);
      if (!mounted) return;
      _envs = envs;
      if (_editing case (final env, final name)) {
        final config = await _api.envMcp(env);
        final raw = config.servers[name];
        if (!mounted) return;
        if (raw is! Map) throw ApiException(404, context.l10n.mcpNotFound);
        _location = 'env:$env';
        _name.text = name;
        _fill(Map<String, dynamic>.from(raw));
      } else {
        _location = _remote;
      }
      _initial = _snapshot;
      if (mounted) {
        setState(() => _loading = false);
        widget.session.onScenario(context, 'mcp.create.command', () {
          _paste.text = r'npx -y @modelcontextprotocol/server-filesystem ~/Documents';
          _pasted(_paste.text);
        });
        widget.session.onScenario(context, 'mcp.create.json', () {
          _location = 'env:${envs.firstWhere((e) => _unavailable(e) == null).name}';
          _paste.text = _demoJson;
          _pasted(_paste.text);
        });
        widget.session.onScenario(context, 'mcp.create.failed', () async {
          _location = 'env:${envs.firstWhere((e) => _unavailable(e) == null).name}';
          _paste.text = 'missing-server --stdio';
          _pasted(_paste.text);
          await _save();
        });
      }
    } on ApiException catch (e) {
      if (e.unauthorized) await session.unauthorized();
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = e.message;
        });
      }
    }
  }

  void _fill(Map<String, dynamic> raw) {
    _localUrl = raw['url'] is String;
    _url.text = raw['url'] as String? ?? '';
    _command.text = raw['command'] as String? ?? '';
    _args = [
      for (final a in raw['args'] as List? ?? const []) ['$a'],
    ];
    _env = [
      for (final e in (raw['env'] as Map? ?? const {}).entries) ['${e.key}', '${e.value}'],
    ];
    _cwd.text = raw['cwd'] as String? ?? '';
    _disabled = raw['enabled'] == false ? true : null;
    if (_cwd.text.isNotEmpty) _advanced = true;
  }

  // The remote URL is the actual destination, not a second copy of a paste
  // buffer. Editing it must invalidate the previous destination's token.
  void _remoteChanged(String text) {
    _token.clear();
    _pasted(text, fromAddress: true);
  }

  void _pasted(String text, {bool fromAddress = false}) {
    final result = parseMcpPaste(text);
    // Typing an address passes through words that look like commands. Only a
    // paste or a replacement, not one typed or deleted character, may move the
    // service to another place.
    final before = _pastedText;
    final pasted =
        !((text.length == before.length + 1 && text.startsWith(before)) ||
            (before.length == text.length + 1 && before.startsWith(text)));
    _pastedText = text;
    void suggest(String name) {
      final current = _name.text.trim();
      if (current.isNotEmpty && current != _suggested) return;
      _name.text = _suggested = name;
    }

    if (fromAddress) {
      // Keep partial URLs in the address field while typing. A pasted local
      // setup must not be treated as a remote URL when no host is available.
      final localConfig =
          result is PastedServers &&
          (result.servers.length != 1 || result.servers.values.single['url'] == null);
      final command =
          result is PastedCommand &&
          pasted &&
          text.trim().contains(RegExp(r'\s')) &&
          !text.contains('://') &&
          !text.trimLeft().toLowerCase().startsWith('http');
      if ((result is PastedCommand && !command) ||
          result == null ||
          ((command || localConfig) && _firstEnv == _remote)) {
        setState(() {
          _clearError();
          _batch = null;
          _pasteInvalid = false;
          if (_name.text == _suggested) _name.clear();
        });
        return;
      }
      if (command || localConfig) {
        _paste.text = text;
        _url.clear();
      }
    }
    setState(() {
      _clearError();
      _batch = null;
      _pasteInvalid = text.trim().isNotEmpty && result == null;
      switch (result) {
        case PastedUrl(:final url):
          if (pasted && !_isRemote && _target?.wsl != null) _location = _remote;
          _localUrl = !_isRemote;
          if (!fromAddress) _url.text = url;
          _command.clear();
          _args = [];
          _env = [];
          suggest(suggestMcpName(url: url));
        case PastedCommand(:final command, :final args, :final env):
          if (pasted && _isRemote) _location = _firstEnv;
          _localUrl = false;
          _url.clear();
          _command.text = command;
          _args = [
            for (final a in args) [a],
          ];
          _env = [
            for (final e in env.entries) [e.key, e.value],
          ];
          suggest(suggestMcpName(command: command, args: args));
        case PastedServers(:final servers) when servers.length == 1:
          final MapEntry(key: name, value: raw) = servers.entries.single;
          if (raw['url'] == null && _isRemote) {
            _location = _firstEnv;
            if (_isRemote) {
              _pasteInvalid = true;
              return;
            }
          }
          if (_isRemote) {
            _url.text = raw['url'] as String;
          } else {
            _fill(raw);
          }
          suggest(
            name.isNotEmpty
                ? name
                : suggestMcpName(url: raw['url'] as String?, command: raw['command'] as String?),
          );
        case PastedServers(:final servers):
          if (_isRemote) _location = _firstEnv;
          _batch = servers;
          _picked
            ..clear()
            ..addAll(servers.keys);
        case null:
          break;
      }
    });
  }

  String? get _firstEnv {
    final e = _envs?.where((e) => _unavailable(e) == null).firstOrNull;
    return e == null ? _remote : 'env:${e.name}';
  }

  void _clearError() {
    _error = _errorDetail = null;
    _errorField = null;
    _failedTest = false;
    _badVariables = {};
  }

  /// Client-side checks with the same rules envd applies.
  bool _validate() {
    final l = context.l10n;
    if (_batch != null) {
      if (_picked.isEmpty) {
        _error = l.mcpPickOne;
        return false;
      }
      return true;
    }
    if (_isRemote || _localUrl) {
      final uri = Uri.tryParse(_url.text.trim());
      if (uri == null || !(uri.scheme == 'https' || uri.scheme == 'http') || uri.host.isEmpty) {
        _error = l.mcpUrlNeeded;
        _errorField = McpField.url;
        return false;
      }
    }
    if (_name.text.trim().isEmpty) {
      _error = l.mcpNameNeeded;
      _errorField = McpField.name;
      return false;
    }
    if (_isRemote || _localUrl) return true;
    if (_command.text.trim().isEmpty) {
      _error = l.mcpCommandNeeded;
      _errorField = McpField.command;
      return false;
    }
    _badVariables = {
      for (final (i, row) in _env.indexed)
        if (row[0].trim().isNotEmpty &&
            (!variableName.hasMatch(row[0].trim()) || row[0].toUpperCase().startsWith('ENVD_')))
          i,
    };
    if (_badVariables.isNotEmpty) {
      _error = l.mcpErrorVariables;
      _errorField = McpField.variables;
      return false;
    }
    return true;
  }

  Map<String, dynamic> get _localConfig => {
    if (_localUrl)
      'url': _url.text.trim()
    else ...{
      'command': _command.text.trim(),
      if (_args.any((a) => a[0].isNotEmpty))
        'args': [
          for (final a in _args)
            if (a[0].isNotEmpty) a[0],
        ],
      if (_env.any((e) => e[0].trim().isNotEmpty))
        'env': {
          for (final e in _env)
            if (e[0].trim().isNotEmpty) e[0].trim(): e[1],
        },
      if (_cwd.text.trim().isNotEmpty) 'cwd': _cwd.text.trim(),
    },
    if (_disabled == true) 'enabled': false,
  };

  Future<void> _save({bool anyway = false}) async {
    await runCommand(
      () async {
        if (_error != null) return;
        final session = widget.session;
        final l = context.l10n;
        try {
          if (_isRemote) {
            final s = await _api.addMcpServer(
              title: _name.text.trim(),
              url: _url.text.trim(),
              auth: _auth,
              token: _auth == 'token' ? _token.text.trim() : null,
              header: _auth == 'token' ? _header.text.trim() : null,
              scheme: _auth == 'token' ? _scheme.text.trim() : null,
            );
            if (!mounted) return;
            _token.clear();
            _finish(s.id, s.status == 'connected' ? l.mcpFoundTools(s.tools.length) : null);
            if (s.status == 'needs_auth' && s.auth == 'oauth') {
              // The detail page shows progress; a failed sign-in can be retried there.
              unawaited(
                signInMcp(
                  session.api,
                  s.id,
                ).then((_) => session.queries.invalidate([Queries.mcpServers]), onError: (_) {}),
              );
            }
            return;
          }
          final env = _envName!;
          final Map<String, dynamic> set;
          final remove = <String>[];
          if (_batch case final batch?) {
            set = {for (final name in _picked) name: batch[name]};
          } else {
            final name = _name.text.trim();
            set = {name: _localConfig};
            if (_editing case (_, final old) when old != name) remove.add(old);
          }
          final config = await _api.updateEnvMcp(env, set: set, remove: remove, allowErrors: anyway);
          final tools = config.status.where((s) => set.containsKey(s.name)).fold(0, (n, s) => n + s.tools);
          final failed = config.status
              .where((s) => set.containsKey(s.name) && s.state == 'error')
              .firstOrNull;
          session.queries.invalidate([Queries.envs]);
          _finish(
            set.length == 1 ? McpEntry.localId(env, set.keys.single) : null,
            failed == null ? l.mcpFoundTools(tools) : null,
          );
        } on ApiException catch (e) {
          if (e.unauthorized) {
            await session.unauthorized();
            return;
          }
          if (!mounted) return;
          final (sentence, field) = explainMcpError(l, e.message);
          setState(() {
            _error = sentence;
            _errorDetail = e.message;
            _errorField = field;
            _failedTest = !_isRemote && e.status == 400;
          });
        }
      },
      onStart: () {
        _clearError();
        if (!_validate()) _errorDetail = null;
      },
      onFinish: _revealError,
    );
  }

  void _finish(String? id, String? message) {
    if (!mounted) return;
    _initial = _snapshot;
    releaseDraft();
    if (message != null) TRToast.show(context, message: message, variant: TRStatusVariant.success);
    context.go(
      id == null ? Routes.settingsCategory(SettingsCategory.mcp) : Routes.detail(SettingsCategory.mcp, id),
    );
  }

  String? _fieldError(McpField f) => _errorField == f ? _error : null;

  void _edited(McpField field) {
    if (_errorField == field || _failedTest) setState(_clearError);
  }

  Widget _locationSection() {
    final l = context.l10n;
    return Section.list(
      title: l.mcpStepWhere,
      children: [
        TRSelect<String>.controlled(
          label: l.mcpWhere,
          inlineValue: true,
          presentation: TRSelectPresentation.adaptive(context),
          value: _location,
          enabled: !commandBusy,
          onValueChange: (v) {
            if (v == null || !mounted) return;
            setState(() {
              if (v != _location) {
                _token.clear();
                _pastedText = '';
                _pasteInvalid = false;
                if (v == _remote) _batch = null;
              }
              _location = v;
              _clearError();
              if (v == _remote) _localUrl = false;
              if (v != _remote && _url.text.isNotEmpty && _command.text.isEmpty) _localUrl = true;
            });
          },
          items: [
            TRSelectItem(value: _remote, label: l.mcpInternet, description: l.mcpInternetHint),
            for (final e in _envs ?? const <EnvInfo>[])
              if (_unavailable(e) case final reason)
                TRSelectItem(
                  value: 'env:${e.name}',
                  label: e.displayName,
                  description: reason ?? (e.wsl != null ? l.mcpEnvHintWsl : l.mcpEnvHint(e.displayName)),
                  enabled: reason == null,
                ),
          ],
        ),
      ],
    );
  }

  Widget _serviceSection() {
    final l = context.l10n;
    final editing = _editing != null;
    return Section(
      title: l.mcpConnection,
      child: TRFlowColumn.group(
        children: [
          if (!editing) ...[
            TRSettingsForm(
              children: [
                TRTextField(
                  key: _isRemote ? _fields[McpField.url] : const ValueKey('paste'),
                  label: _isRemote ? l.mcpServerURL : l.mcpPaste,
                  controller: _isRemote ? _url : _paste,
                  minLines: _isRemote ? 1 : 2,
                  maxLines: 6,
                  placeholder: _isRemote
                      ? 'https://mcp.example.com/mcp'
                      : 'npx -y @modelcontextprotocol/server-filesystem ~/Documents',
                  onChanged: _isRemote ? _remoteChanged : _pasted,
                  errorText: _isRemote
                      ? _fieldError(McpField.url)
                      : _pasteInvalid
                      ? l.mcpPasteUnknown
                      : null,
                ),
              ],
            ),
            TRDisclosureButton(label: Text(l.mcpPasteHelp), content: AppText.detail(l.mcpPasteHint)),
          ],
          if (_batch case final batch?) ...[
            TRSettingsGroup(
              children: [
                for (final MapEntry(key: name, value: raw) in batch.entries)
                  TRNavigationRow.staticContent(
                    leading: TRCheckbox(
                      checked: _picked.contains(name),
                      // No label: the row's own text names it, the checkbox adds its state.
                      disabled: commandBusy,
                      onCheckedChange: (v) => setState(() {
                        if (v) {
                          _picked.add(name);
                        } else {
                          _picked.remove(name);
                        }
                        _clearError();
                      }),
                    ),
                    label: Text(name.isEmpty ? l.mcpUnnamed : name),
                    // The badge shares the description line so long commands fit a phone.
                    description: Wrap(
                      spacing: TRLayoutGap.inline,
                      runSpacing: TRLayoutGap.caption,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (_target?.mcpServers.any((s) => s.name == name) == true)
                          TRBadge(variant: TRStatusVariant.warning, child: Text(l.mcpReplaces)),
                        Text(
                          (raw['url'] ?? [raw['command'], ...?raw['args'] as List?].join(' ')).toString(),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ] else ...[
            TRSettingsForm(
              children: [
                TRTextField(
                  key: _fields[McpField.name],
                  inlineValue: true,
                  label: l.commonName,
                  controller: _name,
                  placeholder: _isRemote ? 'Notion' : 'filesystem',
                  errorText: _fieldError(McpField.name),
                  onChanged: (_) => _edited(McpField.name),
                  textInputAction: TextInputAction.next,
                ),
                if (!_isRemote && _localUrl)
                  TRTextField(
                    key: _fields[McpField.url],
                    label: l.mcpServerURL,
                    controller: _url,
                    placeholder: 'https://mcp.example.com/mcp',
                    keyboardType: TextInputType.url,
                    errorText: _fieldError(McpField.url),
                    onChanged: (_) {
                      _token.clear();
                      _edited(McpField.url);
                    },
                  )
                else if (!_isRemote)
                  TRTextField(
                    key: _fields[McpField.command],
                    label: l.mcpCommand,
                    controller: _command,
                    placeholder: 'npx',
                    errorText: _fieldError(McpField.command),
                    onChanged: (_) => _edited(McpField.command),
                  ),
              ],
            ),
            if (!_isRemote && !_localUrl) AppText.support(l.mcpCommandHint),
            if (!_isRemote && !_localUrl) ...[
              TRTextRows(
                settings: true,
                label: l.mcpArguments,
                cellLabel: (i, _) => l.mcpArgumentNumber(i + 1),
                description: l.mcpArgumentsHint,
                value: _args,
                placeholders: const ['--flag'],
                addLabel: l.mcpAddArgument,
                removeLabel: (i) => l.mcpRemoveRow('${i + 1}'),
                disabled: commandBusy,
                onChanged: (v) => setState(() {
                  _args = v;
                  if (_failedTest) _clearError();
                }),
              ),
              TRTextRows(
                settings: true,
                key: _fields[McpField.variables],
                label: l.mcpVariables,
                cellLabel: (i, j) => j == 0 ? l.mcpVariableNumber(i + 1) : l.mcpVariableValueNumber(i + 1),
                description: l.mcpVariablesHint(r'${env:NAME}'),
                value: _env,
                placeholders: const ['API_KEY', r'${env:API_KEY}'],
                addLabel: l.mcpAddVariable,
                removeLabel: (i) => l.mcpRemoveRow('${i + 1}'),
                errorText: _fieldError(McpField.variables),
                invalidRows: _badVariables,
                disabled: commandBusy,
                onChanged: (v) => setState(() {
                  _env = v;
                  if (_errorField == McpField.variables || _failedTest) _clearError();
                }),
              ),
              TRSettingsForm(
                children: [
                  TRDisclosureRow(
                    open: _advanced,
                    onOpenChange: (v) => setState(() => _advanced = v),
                    label: Text(l.mcpAdvanced),
                    content: TRDividedRows(
                      children: [
                        AppText.support(l.mcpFolderHint),
                        TRTextField(
                          key: _fields[McpField.folder],
                          label: l.mcpFolder,
                          controller: _cwd,
                          placeholder: '~/projects',
                          errorText: _fieldError(McpField.folder),
                          onChanged: (_) => _edited(McpField.folder),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _authSection() {
    final l = context.l10n;
    return Section.list(
      title: l.providerAuthentication,
      description: switch (_auth) {
        'token' => l.mcpSavedInTheVaultItIsNever,
        'oauth' => l.mcpAfterAddingASignInWindowOpens,
        _ => null,
      },
      children: [
        TRSelect<String>.controlled(
          label: l.providerAuth,
          inlineValue: true,
          presentation: TRSelectPresentation.adaptive(context),
          value: _auth,
          enabled: !commandBusy,
          onValueChange: (v) {
            if (!mounted || v == null || v == _auth) return;
            setState(() {
              _token.clear();
              _auth = v;
              _clearError();
            });
          },
          items: [
            TRSelectItem(value: 'oauth', label: l.settingsAccount, description: l.mcpAuthAccount),
            TRSelectItem(value: 'token', label: l.mcpAuthKey, description: l.mcpAuthKeyHint),
            TRSelectItem(value: 'none', label: l.mcpAuthNone, description: l.mcpAuthNoneHint),
          ],
        ),
        if (_auth == 'token') ...[
          TRTextField(label: l.mcpToken, controller: _token, obscureText: true, maxLines: 1),
          TRDisclosureRow(
            label: Text(l.mcpAdvanced),
            content: TRDividedRows(
              children: [
                AppText.support(l.mcpTokenReplacement('{token}')),
                TRTextField(inlineValue: true, label: l.mcpHeader, controller: _header),
                TRTextField(inlineValue: true, label: l.mcpValue, controller: _scheme),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _resultNotice() {
    final l = context.l10n;
    return TRFlowColumn.related(
      children: [
        AppText.support(_isRemote ? l.mcpStepTestRemoteHint : l.mcpStepTestHint),
        if (_error case final message?)
          TRAlert(
            key: _result,
            variant: TRStatusVariant.danger,
            icon: const Icon(LucideIcons.circleAlert),
            title: Text(_failedTest ? l.mcpCouldNotConnect : l.mcpCheckFields),
            description: _errorField != null && _errorDetail == null
                ? null
                : TRFlowColumn.related(
                    mainAxisSize: MainAxisSize.max,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(message),
                      if (_errorDetail case final raw? when raw != message)
                        TRDisclosureButton(
                          label: Text(l.mcpShowDetails),
                          content: AppText.selectableCode(raw),
                        ),
                    ],
                  ),
            actions: [
              if (_failedTest)
                TRButton(
                  appearance: AppAction.alternative,
                  onPressed: commandBusy ? null : () => _save(anyway: true),
                  child: Text(l.mcpSaveAnyway),
                ),
            ],
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final editing = _editing != null;
    final title = editing ? _editing.$2 : l.mcpAddServer;
    final where = _target?.displayName ?? _editing?.$1;
    final label = _isRemote ? l.mcpAdd : l.commonSave;
    return SettingsPage(
      pattern: Editing(label: label, save: _loading || _loadError != null ? null : _save, busy: commandBusy),
      leading: widget.leading,
      heading: SettingsHeading.secondary(title, readingColumn: true),
      error: _loadError,
      retry: _load,
      children: [
        if (_loading)
          const LoadingRegion(child: LoadingRows(settings: true, widths: [.4, .5, .3], description: true))
        else if (_loadError == null)
          AbsorbPointer(
            absorbing: commandBusy,
            child: Semantics(
              container: true,
              explicitChildNodes: true,
              child: TRFlowColumn.pageGroups(
                children: [
                  if (editing && where != null) AppText.secondary(l.mcpEditRunsOn(where)),
                  if (!editing)
                    TRFlowColumn.related(children: [_locationSection(), AppText.support(l.mcpSharedScope)]),
                  _serviceSection(),
                  if (!editing && _isRemote) _authSection(),
                  _resultNotice(),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

const _demoJson = '''{
  "mcpServers": {
    "filesystem": { "command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "~/Documents"] },
    "github": { "command": "docker", "args": ["run", "-i", "--rm", "ghcr.io/github/github-mcp-server"], "env": { "GITHUB_TOKEN": "\${env:GITHUB_TOKEN}" } },
    "memory": { "command": "npx", "args": ["-y", "@modelcontextprotocol/server-memory"] }
  }
}''';
