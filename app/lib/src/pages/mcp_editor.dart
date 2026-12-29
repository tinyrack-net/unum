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
  bool _selectedEnv = false;
  bool _supportsDisabledSave = false;

  /// The last name filled in from the paste box; typed names are kept.
  String _suggested = '';
  TextEditingController get _paste => _draft.url;
  final _token = TextEditingController();
  final _header = TextEditingController(text: 'Authorization');
  final _scheme = TextEditingController(text: 'Bearer {token}');
  String _auth = 'oauth';

  /// Several pasted `mcpServers` entries; saved together.
  Map<String, Map<String, dynamic>>? _batch;
  final _picked = <String>{};
  String? _pasteError;
  int _inputLength = 0;
  bool _typingCommand = false;

  bool _loading = true;
  String? _loadError;
  String _initial = '';
  @override
  bool get saving => commandBusy;
  @override
  bool get dirty => _snapshot != _initial;

  String get _snapshot => [
    _location,
    jsonEncode(_batch),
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
    for (final c in [..._draft.controllers, _token, _header, _scheme]) {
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
    for (final c in [_token, _header, _scheme]) {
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

  // The input is the destination for URLs. Import commands and JSON into
  // editable rows once; never keep a second, stale copy of those rows.
  void _pasted(String text, {bool submit = false}) {
    final incremental = (text.length - _inputLength).abs() <= 1;
    _typingCommand = false;
    _inputLength = text.length;
    _token.clear();
    _draft.clearError();
    _batch = null;
    _picked.clear();
    _pasteError = null;
    final result = parseMcpPaste(text);
    final input = text.trim();
    final l = context.l10n;
    void suggest(String name) {
      final current = _draft.name.text.trim();
      if (current.isNotEmpty && current != _suggested) return;
      _draft.name.text = _suggested = name;
    }

    void address(String url, [String name = '']) {
      if (!_selectedEnv && !(_draft.localUrl && _draft.disabled)) _location = _remote;
      if (url != text) _paste.text = url;
      _inputLength = url.length;
      _draft.command.clear();
      _draft.cwd.clear();
      _draft.args = [];
      _draft.env = [];
      if (!_draft.localUrl) _draft.disabled = false;
      _draft.localUrl = !_isRemote;
      suggest(name.isEmpty ? suggestMcpName(url: url) : name);
    }

    setState(() {
      if (result is PastedUrl) {
        address(text);
        return;
      }
      if (result is PastedServers && result.servers.length == 1) {
        final entry = result.servers.entries.single;
        if (entry.value['enabled'] != false && entry.value['url'] is String) {
          _draft.disabled = false;
          address(entry.value['url'] as String, entry.key);
          return;
        }
      }
      // A partial or malformed address must never become a command.
      if (input.isEmpty ||
          result == null ||
          (result is PastedCommand &&
              ('https://'.startsWith(input.toLowerCase()) ||
                  'http://'.startsWith(input.toLowerCase()) ||
                  result.command.contains('://')))) {
        if (input.isEmpty || _draft.localUrl || _isRemote) suggest('');
        if (input.isEmpty) _draft.localUrl = false;
        if (input.isNotEmpty && result == null) _pasteError = l.mcpPasteUnknown;
        return;
      }
      // Do not consume a command one keystroke at a time.
      if (result is PastedCommand && incremental && !submit) {
        _typingCommand = true;
        return;
      }
      if (_isRemote) {
        final available = _envs!.where((e) => _unavailable(e) == null);
        if (available.isEmpty) {
          _pasteError = l.mcpNoAvailableEnv;
          return;
        }
        _location = available.length == 1 ? 'env:${available.single.name}' : null;
      }
      _inputLength = 0;
      switch (result) {
        case PastedCommand(:final command, :final args, :final env):
          _draft.fill({'command': command, 'args': args, 'env': env});
          suggest(suggestMcpName(command: command, args: args));
        case PastedServers(:final servers) when servers.length == 1:
          final entry = servers.entries.single;
          _draft.fill(entry.value);
          _inputLength = _paste.text.length;
          suggest(
            entry.key.isNotEmpty
                ? entry.key
                : suggestMcpName(
                    url: _draft.localUrl ? _paste.text : null,
                    command: _draft.command.text,
                    args: _draft.args.map((row) => row.first).toList(),
                  ),
          );
        case PastedServers(:final servers):
          _draft.fill({});
          suggest('');
          _batch = servers;
          _picked.addAll(servers.keys);
        case PastedUrl():
          break;
      }
    });
  }

  bool get _disabled =>
      _batch == null ? _draft.disabled : _picked.any((name) => _batch![name]!['enabled'] == false);
  bool get _mixed => _batch != null && _disabled && _picked.any((name) => _batch![name]!['enabled'] != false);

  bool _validate() {
    final l = context.l10n;
    if (_pasteError != null || (!_isRemote && !_draft.localUrl && _paste.text.isNotEmpty)) {
      _draft.error = _pasteError ?? l.mcpUrlNeeded;
      _draft.errorField = McpField.url;
      return false;
    }
    if (_location == null || _mixed) {
      _draft.error = _mixed ? l.mcpMixedEnabled : l.requestRequiredField(l.mcpWhere);
      return false;
    }
    if (_batch == null) return _draft.validate(l, remote: _isRemote);
    if (_picked.isEmpty) _draft.error = l.mcpPickOne;
    return _picked.isNotEmpty;
  }

  Future<void> _save({bool anyway = false}) async {
    if (_typingCommand) {
      _pasted(_paste.text, submit: true);
      return; // Review the selected computer and arguments before saving.
    }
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
          final Map<String, Map<String, dynamic>> set;
          if (_batch case final batch?) {
            set = {for (final name in _picked) name: batch[name]!};
          } else {
            final name = _draft.name.text.trim();
            set = {name: _draft.config()};
          }
          if (_disabled && !anyway) {
            final current = await _api.envMcp(env);
            if (!mounted) return;
            if (!current.supportsDisabledSave) {
              _draft.error = l.mcpDisabledUnsupported;
              return;
            }
          }
          final disabled = anyway || _disabled;
          final config = disabled
              ? await _api.saveDisabledMcp(
                  env,
                  set: {
                    for (final entry in set.entries) entry.key: {...entry.value, 'enabled': false},
                  },
                )
              : await _api.updateEnvMcp(env, set: set);
          final tools = config.status.where((s) => set.containsKey(s.name)).fold(0, (n, s) => n + s.tools);
          final failed = config.status
              .where((s) => set.containsKey(s.name) && s.state == 'error')
              .firstOrNull;
          session.queries.invalidate([Queries.envs]);
          _finish(
            set.length == 1 ? McpEntry.localId(env, set.keys.single) : null,
            !disabled && failed == null ? l.mcpFoundTools(tools) : null,
          );
        } on ApiException catch (e) {
          if (e.unauthorized) {
            await session.unauthorized();
            return;
          }
          if (!mounted) return;
          if (!_isRemote && !anyway && !_disabled && e.status == 400) {
            try {
              _supportsDisabledSave = (await _api.envMcp(_envName!)).supportsDisabledSave;
            } on ApiException catch (probe) {
              if (probe.unauthorized) await session.unauthorized();
              // Keep the original connection error if capabilities are unavailable.
            }
          }
          if (mounted) setState(() => _draft.fail(l, e, test: !_isRemote && !anyway && !_disabled));
        }
      },
      onStart: () {
        _draft.clearError();
        _supportsDisabledSave = false;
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
                _selectedEnv = v != _remote;
                if (v == _remote) {
                  _batch = null;
                  _picked.clear();
                }
              }
              _location = v;
              _draft.clearError();
              _draft.localUrl = !_isRemote && _paste.text.isNotEmpty;
            });
          },
          items: [
            TRSelectItem(
              value: _remote,
              label: l.mcpInternet,
              description: l.mcpInternetHint,
              enabled: !_disabled && _batch == null,
            ),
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

  Widget _setupSection() {
    final l = context.l10n;
    return Section.list(
      title: l.mcpConnection,
      children: [
        TRTextField(
          key: _draft.fields[McpField.url],
          label: l.mcpPaste,
          controller: _paste,
          minLines: 2,
          maxLines: 6,
          placeholder: 'npx -y @playwright/mcp',
          onChanged: _pasted,
          onSubmitted: (v) => _pasted(v, submit: true),
          help: TRDisclosureButton(label: Text(l.mcpPasteHelp), content: AppText.detail(l.mcpPasteHint)),
          errorText: _pasteError ?? _draft.errorFor(McpField.url),
        ),
      ],
    );
  }

  Widget _serviceSection() {
    final l = context.l10n;
    return TRFlowColumn.group(
      children: [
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
                      if (raw['enabled'] == false)
                        TRBadge(variant: TRStatusVariant.warning, child: Text(l.mcpOff)),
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
          McpFields(draft: _draft, remote: _isRemote, busy: commandBusy, update: setState, showUrl: false),
      ],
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
          TRTextField(inlineValue: true, label: l.mcpHeader, controller: _header),
          TRTextField(
            inlineValue: true,
            label: l.mcpValue,
            helperText: l.mcpTokenReplacement('{token}'),
            controller: _scheme,
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    // Remote is the default, also before the environments have loaded.
    final remote = _loading || _isRemote;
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
                  _setupSection(),
                  TRFlowColumn.related(children: [_locationSection(), AppText.support(l.mcpSharedScope)]),
                  _serviceSection(),
                  if (_isRemote) _authSection(),
                  McpSaveNotice(
                    draft: _draft,
                    hint: _isRemote
                        ? l.mcpStepTestRemoteHint
                        : _mixed
                        ? l.mcpMixedEnabled
                        : _disabled
                        ? l.mcpSaveAnyway
                        : l.mcpStepTestHint,
                    busy: commandBusy,
                    saveAnyway: _supportsDisabledSave ? () => _save(anyway: true) : null,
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
  bool localUrl = false, disabled = false;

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
    this.showUrl = true,
    super.key,
  });
  final McpDraft draft;
  final bool busy, remote;
  final void Function(VoidCallback) update;

  /// A row above the name.
  final Widget? leading;
  final bool showUrl;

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
            if (showUrl && !remote && draft.localUrl)
              TRTextField(
                key: draft.fields[McpField.url],
                label: l.mcpServerURL,
                controller: draft.url,
                placeholder: 'https://mcp.example.com/mcp',
                keyboardType: TextInputType.url,
                errorText: draft.errorFor(McpField.url),
                onChanged: (_) {
                  edited(McpField.url);
                },
              )
            else if (!remote && !draft.localUrl)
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
              TRTextField(
                inlineValue: true,
                key: draft.fields[McpField.folder],
                label: l.mcpFolder,
                helperText: l.mcpFolderHint,
                controller: draft.cwd,
                placeholder: '~/projects',
                errorText: draft.errorFor(McpField.folder),
                onChanged: (_) => edited(McpField.folder),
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
  final VoidCallback? saveAnyway;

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
              if (draft.failedTest && saveAnyway != null)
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
