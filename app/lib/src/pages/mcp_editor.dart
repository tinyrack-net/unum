import '../action_roles.dart';
import '../command_lane.dart';

import 'dart:async';
import 'dart:convert';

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

/// Adds a service. Its detail page edits it.
class McpEditor extends StatefulWidget {
  const McpEditor({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<McpEditor> createState() => _McpEditorState();
}

class _McpEditorState extends State<McpEditor> with CommandLane, SettingsEditorController {
  CoreApi get _api => widget.session.api;
  final _draft = McpDraft();

  List<EnvInfo>? _envs;
  String? _location;
  String _pastedText = '';

  /// The last name filled in from the paste box; typed names are kept.
  String _suggested = '';
  final _paste = TextEditingController();
  final _token = TextEditingController();
  final _header = TextEditingController(text: 'Authorization');
  final _scheme = TextEditingController(text: 'Bearer {token}');
  String _auth = 'oauth';

  /// Several pasted `mcpServers` entries; saved together.
  Map<String, Map<String, dynamic>>? _batch;
  final _picked = <String>{};
  bool _pasteInvalid = false;

  bool _loading = true;
  String? _loadError;
  String _initial = '';
  @override
  bool get saving => commandBusy;
  @override
  bool get dirty => _snapshot != _initial;

  String get _snapshot => [
    _location,
    _paste.text,
    _draft.snapshot,
    _token.text,
    _header.text,
    _scheme.text,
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
    for (final c in [_paste, ..._draft.controllers, _token, _header, _scheme]) {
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
    for (final c in [_paste, _token, _header, _scheme]) {
      c.dispose();
    }
    _draft.dispose();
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
      _location = _remote;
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
      final current = _draft.name.text.trim();
      if (current.isNotEmpty && current != _suggested) return;
      _draft.name.text = _suggested = name;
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
          _draft.clearError();
          _batch = null;
          _pasteInvalid = false;
          if (_draft.name.text == _suggested) _draft.name.clear();
        });
        return;
      }
      if (command || localConfig) {
        _paste.text = text;
        _draft.url.clear();
      }
    }
    setState(() {
      _draft.clearError();
      _batch = null;
      _pasteInvalid = text.trim().isNotEmpty && result == null;
      switch (result) {
        case PastedUrl(:final url):
          if (pasted && !_isRemote && _target?.wsl != null) _location = _remote;
          _draft.localUrl = !_isRemote;
          if (!fromAddress) _draft.url.text = url;
          _draft.command.clear();
          _draft.args = [];
          _draft.env = [];
          suggest(suggestMcpName(url: url));
        case PastedCommand(:final command, :final args, :final env):
          if (pasted && _isRemote) _location = _firstEnv;
          _draft.localUrl = false;
          _draft.url.clear();
          _draft.command.text = command;
          _draft.args = [
            for (final a in args) [a],
          ];
          _draft.env = [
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
            _draft.url.text = raw['url'] as String;
          } else {
            _draft.fill(raw);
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

  bool _validate() {
    final l = context.l10n;
    if (_batch == null) return _draft.validate(l, remote: _isRemote);
    if (_picked.isEmpty) _draft.error = l.mcpPickOne;
    return _picked.isNotEmpty;
  }

  Future<void> _save({bool anyway = false}) async {
    await runCommand(
      () async {
        if (_draft.error != null) return;
        final session = widget.session;
        final l = context.l10n;
        try {
          if (_isRemote) {
            final s = await _api.addMcpServer(
              title: _draft.name.text.trim(),
              url: _draft.url.text.trim(),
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
          if (_batch case final batch?) {
            set = {for (final name in _picked) name: batch[name]};
          } else {
            final name = _draft.name.text.trim();
            set = {name: _draft.config()};
          }
          final config = await _api.updateEnvMcp(env, set: set, allowErrors: anyway);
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
          setState(() => _draft.fail(l, e, test: !_isRemote));
        }
      },
      onStart: () {
        _draft.clearError();
        _validate();
      },
      onFinish: () => _draft.reveal(context),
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
              _draft.clearError();
              if (v == _remote) _draft.localUrl = false;
              if (v != _remote && _draft.url.text.isNotEmpty && _draft.command.text.isEmpty) {
                _draft.localUrl = true;
              }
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
    return Section(
      title: l.mcpConnection,
      child: TRFlowColumn.group(
        children: [
          ...[
            TRSettingsForm(
              children: [
                TRTextField(
                  key: _isRemote ? _draft.fields[McpField.url] : const ValueKey('paste'),
                  label: _isRemote ? l.mcpServerURL : l.mcpPaste,
                  controller: _isRemote ? _draft.url : _paste,
                  minLines: _isRemote ? 1 : 2,
                  maxLines: 6,
                  placeholder: _isRemote
                      ? 'https://mcp.example.com/mcp'
                      : 'npx -y @modelcontextprotocol/server-filesystem ~/Documents',
                  onChanged: _isRemote ? _remoteChanged : _pasted,
                  errorText: _isRemote
                      ? _draft.errorFor(McpField.url)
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
                        _draft.clearError();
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
          ] else
            McpFields(
              draft: _draft,
              remote: _isRemote,
              busy: commandBusy,
              update: setState,
              onUrl: _token.clear,
            ),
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
              _draft.clearError();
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

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    // Remote is the default, also before the environments have loaded.
    final remote = _envName == null;
    return SettingsPage(
      pattern: Editing(
        label: remote ? l.mcpAdd : l.commonSave,
        saveIcon: remote ? LucideIcons.plus : LucideIcons.save,
        // An incomplete draft can still be submitted: that explains what is missing.
        save: _loading || _loadError != null || !dirty ? null : _save,
        busy: commandBusy,
      ),
      leading: widget.leading,
      heading: SettingsHeading.secondary(l.mcpAddServer, readingColumn: true),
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
                  TRFlowColumn.related(children: [_locationSection(), AppText.support(l.mcpSharedScope)]),
                  _serviceSection(),
                  if (_isRemote) _authSection(),
                  McpSaveNotice(
                    draft: _draft,
                    hint: _isRemote ? l.mcpStepTestRemoteHint : l.mcpStepTestHint,
                    busy: commandBusy,
                    saveAnyway: () => _save(anyway: true),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// The connection fields of one service, its last failure and the entry they
/// came from. The add page and the detail page own one each.
class McpDraft {
  final name = TextEditingController();
  final url = TextEditingController();
  final command = TextEditingController();
  final cwd = TextEditingController();
  late final controllers = [name, url, command, cwd];
  List<List<String>> args = [];
  List<List<String>> env = [];
  bool localUrl = false, advanced = false, disabled = false;

  String? error, errorDetail;
  McpField? errorField;
  bool failedTest = false;
  Set<int> badVariables = {};
  final fields = {for (final field in McpField.values) field: GlobalKey()};
  final result = GlobalKey();

  static const _known = {'url', 'command', 'args', 'env', 'cwd', 'enabled'};

  String get snapshot => jsonEncode([for (final c in controllers) c.text.trim(), args, env, localUrl]);

  void dispose() {
    for (final c in controllers) {
      c.dispose();
    }
  }

  void fill(Map<String, dynamic> raw) {
    localUrl = raw['url'] is String;
    url.text = raw['url'] as String? ?? '';
    command.text = raw['command'] as String? ?? '';
    args = [
      for (final a in raw['args'] as List? ?? const []) ['$a'],
    ];
    env = [
      for (final e in (raw['env'] as Map? ?? const {}).entries) ['${e.key}', '${e.value}'],
    ];
    cwd.text = raw['cwd'] as String? ?? '';
    disabled = raw['enabled'] == false;
    if (cwd.text.isNotEmpty) advanced = true;
  }

  /// The `mcpServers` entry. Fields of [base] without a control here are kept.
  Map<String, dynamic> config([Map<String, dynamic> base = const {}]) => {
    for (final e in base.entries)
      if (!_known.contains(e.key)) e.key: e.value,
    if (localUrl)
      'url': url.text.trim()
    else ...{
      'command': command.text.trim(),
      if (args.any((a) => a[0].isNotEmpty))
        'args': [
          for (final a in args)
            if (a[0].isNotEmpty) a[0],
        ],
      if (env.any((e) => e[0].trim().isNotEmpty))
        'env': {
          for (final e in env)
            if (e[0].trim().isNotEmpty) e[0].trim(): e[1],
        },
      if (cwd.text.trim().isNotEmpty) 'cwd': cwd.text.trim(),
    },
    if (disabled) 'enabled': false,
  };

  /// Compares how two entries connect, whether or not they are turned on.
  static bool sameConnection(Map<String, dynamic> a, Map<String, dynamic> b) {
    String key(Map<String, dynamic> raw) {
      final env = [for (final e in (raw['env'] as Map? ?? const {}).entries) '${e.key}=${e.value}']..sort();
      return jsonEncode([raw['url'], raw['command'], raw['args'] ?? const [], env, raw['cwd'] ?? '']);
    }

    return key(a) == key(b);
  }

  void clearError() {
    error = errorDetail = null;
    errorField = null;
    failedTest = false;
    badVariables = {};
  }

  String? errorFor(McpField f) => errorField == f ? error : null;

  void fail(AppLocalizations l, ApiException e, {required bool test}) {
    final (sentence, field) = explainMcpError(l, e.message);
    error = sentence;
    errorField = field;
    errorDetail = e.message;
    failedTest = test && e.status == 400;
  }

  /// Client-side checks with the same rules envd applies.
  bool validate(AppLocalizations l, {bool remote = false}) {
    bool invalid(String message, McpField field) {
      error = message;
      errorField = field;
      return false;
    }

    if (remote || localUrl) {
      final uri = Uri.tryParse(url.text.trim());
      if (uri == null || !(uri.scheme == 'https' || uri.scheme == 'http') || uri.host.isEmpty) {
        return invalid(l.mcpUrlNeeded, McpField.url);
      }
    }
    if (name.text.trim().isEmpty) return invalid(l.mcpNameNeeded, McpField.name);
    if (remote || localUrl) return true;
    if (command.text.trim().isEmpty) return invalid(l.mcpCommandNeeded, McpField.command);
    badVariables = {
      for (final (i, row) in env.indexed)
        if (row[0].trim().isNotEmpty &&
            (!variableName.hasMatch(row[0].trim()) || row[0].toUpperCase().startsWith('ENVD_')))
          i,
    };
    return badVariables.isEmpty || invalid(l.mcpErrorVariables, McpField.variables);
  }

  void reveal(BuildContext context) {
    if (error == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted || error == null || ModalRoute.isCurrentOf(context) == false) return;
      // Test failures have details and recovery actions below the form.
      final field = errorDetail == null ? fields[errorField]?.currentContext : null;
      final target = field ?? result.currentContext;
      if (target != null) Scrollable.ensureVisible(target, alignment: .5);
    });
  }
}

/// Edits an [McpDraft]. The owner listens to its controllers.
class McpFields extends StatelessWidget {
  const McpFields({
    required this.draft,
    required this.busy,
    required this.update,
    this.remote = false,
    this.leading,
    this.onUrl,
    super.key,
  });
  final McpDraft draft;
  final bool busy, remote;
  final void Function(VoidCallback) update;

  /// A row above the name.
  final Widget? leading;
  final VoidCallback? onUrl;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    void edited(McpField field) {
      if (draft.errorField == field || draft.failedTest) update(draft.clearError);
    }

    return TRFlowColumn.group(
      children: [
        TRSettingsForm(
          children: [
            ?leading,
            TRTextField(
              key: draft.fields[McpField.name],
              inlineValue: true,
              label: l.commonName,
              controller: draft.name,
              placeholder: remote ? 'Notion' : 'filesystem',
              errorText: draft.errorFor(McpField.name),
              onChanged: (_) => edited(McpField.name),
              textInputAction: TextInputAction.next,
            ),
            if (!remote && draft.localUrl)
              TRTextField(
                key: draft.fields[McpField.url],
                label: l.mcpServerURL,
                controller: draft.url,
                placeholder: 'https://mcp.example.com/mcp',
                keyboardType: TextInputType.url,
                errorText: draft.errorFor(McpField.url),
                onChanged: (_) {
                  onUrl?.call();
                  edited(McpField.url);
                },
              )
            else if (!remote)
              TRTextField(
                key: draft.fields[McpField.command],
                label: l.mcpCommand,
                controller: draft.command,
                placeholder: 'npx',
                errorText: draft.errorFor(McpField.command),
                onChanged: (_) => edited(McpField.command),
              ),
          ],
        ),
        if (!remote && !draft.localUrl) AppText.support(l.mcpCommandHint),
        if (!remote && !draft.localUrl) ...[
          TRTextRows(
            settings: true,
            label: l.mcpArguments,
            cellLabel: (i, _) => l.mcpArgumentNumber(i + 1),
            description: l.mcpArgumentsHint,
            value: draft.args,
            placeholders: const ['--flag'],
            addLabel: l.mcpAddArgument,
            removeLabel: (i) => l.mcpRemoveRow('${i + 1}'),
            disabled: busy,
            onChanged: (v) => update(() {
              draft.args = v;
              if (draft.failedTest) draft.clearError();
            }),
          ),
          TRTextRows(
            settings: true,
            key: draft.fields[McpField.variables],
            label: l.mcpVariables,
            cellLabel: (i, j) => j == 0 ? l.mcpVariableNumber(i + 1) : l.mcpVariableValueNumber(i + 1),
            description: l.mcpVariablesHint(r'${env:NAME}'),
            value: draft.env,
            placeholders: const ['API_KEY', r'${env:API_KEY}'],
            addLabel: l.mcpAddVariable,
            removeLabel: (i) => l.mcpRemoveRow('${i + 1}'),
            errorText: draft.errorFor(McpField.variables),
            invalidRows: draft.badVariables,
            disabled: busy,
            onChanged: (v) => update(() {
              draft.env = v;
              if (draft.errorField == McpField.variables || draft.failedTest) draft.clearError();
            }),
          ),
          TRSettingsForm(
            children: [
              TRDisclosureRow(
                open: draft.advanced,
                onOpenChange: (v) => update(() => draft.advanced = v),
                label: Text(l.mcpAdvanced),
                content: TRDividedRows(
                  children: [
                    AppText.support(l.mcpFolderHint),
                    TRTextField(
                      key: draft.fields[McpField.folder],
                      label: l.mcpFolder,
                      controller: draft.cwd,
                      placeholder: '~/projects',
                      errorText: draft.errorFor(McpField.folder),
                      onChanged: (_) => edited(McpField.folder),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

/// What Save does, and why the last one failed.
class McpSaveNotice extends StatelessWidget {
  const McpSaveNotice({
    required this.draft,
    required this.hint,
    required this.busy,
    required this.saveAnyway,
    super.key,
  });
  final McpDraft draft;
  final String hint;
  final bool busy;
  final VoidCallback saveAnyway;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final detail = draft.errorDetail;
    return TRFlowColumn.related(
      children: [
        AppText.support(hint),
        if (draft.error case final message?)
          TRAlert(
            key: draft.result,
            variant: TRStatusVariant.danger,
            icon: const Icon(LucideIcons.circleAlert),
            title: Text(draft.failedTest ? l.mcpCouldNotConnect : l.mcpCheckFields),
            description: draft.errorField != null && detail == null
                ? null
                : TRFlowColumn.related(
                    mainAxisSize: MainAxisSize.max,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(message),
                      if (detail != null && detail != message)
                        TRDisclosureButton(
                          label: Text(l.mcpShowDetails),
                          content: AppText.selectableCode(detail),
                        ),
                    ],
                  ),
            actions: [
              if (draft.failedTest)
                TRButton(
                  appearance: AppAction.alternative,
                  onPressed: busy ? null : saveAnyway,
                  child: Text(l.mcpSaveAnyway),
                ),
            ],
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
