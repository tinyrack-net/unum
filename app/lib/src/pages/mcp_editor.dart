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
  String? _secretId;
  List<SecretInfo> _secrets = const [];
  String? get _httpsOrigin {
    final url = Uri.tryParse(_paste.text.trim());
    return url != null && url.scheme == 'https' && url.host.isNotEmpty && url.userInfo.isEmpty
        ? url.origin
        : null;
  }

  Future<void> _loadSuggestions() async {
    try {
      final entries = await widget.session.queries.fetch(Queries.secrets);
      if (mounted) setState(() => _secrets = entries);
    } on ApiException catch (e) {
      if (e.unauthorized && mounted) await widget.session.unauthorized();
    } on Exception {
      // Manual entry remains available when metadata is unavailable.
    }
  }

  /// Several pasted `mcpServers` entries; saved together.
  Map<String, Map<String, dynamic>>? _batch;
  final _picked = <String>{};
  String? _pasteError;
  int _inputLength = 0;
  bool _typingCommand = false;
  bool _pasteEdited = false;
  bool _tokenEdited = false;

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
    _secretId,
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
    _pasteEdited = true;
    _tokenEdited = false;
    _inputLength = text.length;
    _secretId = null;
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
          _draft.edited.addAll([McpField.command, McpField.name]);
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

  String? get _addressError {
    if (_pasteError != null) return _pasteError;
    if (_typingCommand || _batch != null) return null;
    if (!_isRemote && !_draft.localUrl && _paste.text.isNotEmpty) return context.l10n.mcpUrlNeeded;
    if (_draft.localUrl && _target?.wsl != null) return context.l10n.mcpErrorWslUrl;
    return _draft.errors(context.l10n, remote: _isRemote)[McpField.url];
  }

  String? _entryError(String name, Map<String, dynamic> raw) {
    final l = context.l10n;
    if (raw['url'] != null && _target?.wsl != null) return l.mcpErrorWslUrl;
    return McpDraft.connectionErrors(
      l,
      name: name,
      url: raw['url'] as String?,
      command: raw['command'] as String?,
      variables: (raw['env'] as Map?)?.keys.cast<String>() ?? const [],
    ).values.firstOrNull;
  }

  String? get _tokenError {
    if (_secretId != null && _httpsOrigin != null) return null;
    final value = _token.text.trim();
    if (value.isEmpty) return context.l10n.mcpTokenNeeded;
    return value.contains(RegExp(r'[\x00-\x1f\x7f]')) ? context.l10n.errorApiKey : null;
  }

  String? get _headerError {
    final value = _header.text.trim();
    return value.isNotEmpty && !RegExp(r"^[!#$%&'*+.^_`|~0-9a-zA-Z-]+$").hasMatch(value)
        ? context.l10n.errorHeaderName
        : null;
  }

  String? get _schemeError {
    final value = _scheme.text.trim();
    return value.isNotEmpty && (!value.contains('{token}') || value.contains(RegExp(r'[\x00-\x1f\x7f]')))
        ? context.l10n.mcpTokenReplacement('{token}')
        : null;
  }

  bool get _valid {
    if (_loading || _loadError != null || _addressError != null) return false;
    // A typed command first opens the review step; it never writes directly.
    if (_typingCommand) return true;
    if (_location == null || _mixed) return false;
    if (_batch case final batch?) {
      return _picked.isNotEmpty && _picked.every((name) => _entryError(name, batch[name]!) == null);
    }
    if (_isRemote &&
        _auth == 'token' &&
        (_tokenError != null || _headerError != null || _schemeError != null)) {
      return false;
    }
    return _draft.errors(context.l10n, remote: _isRemote).isEmpty;
  }

  Future<void> _save({bool anyway = false}) async {
    if (!_valid) return;
    if (_typingCommand) {
      _pasted(_paste.text, submit: true);
      return; // Review the selected computer and arguments before saving.
    }
    await runCommand(
      () async {
        final session = widget.session;
        final l = context.l10n;
        try {
          if (_isRemote) {
            final s = await _api.addMcpServer(
              title: _draft.name.text.trim(),
              url: _draft.url.text.trim(),
              auth: _auth,
              token: _auth == 'token' && _secretId == null ? _token.text.trim() : null,
              secretId: _auth == 'token' && _httpsOrigin != null ? _secretId : null,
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
                _secretId = null;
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
          errorText: (_pasteEdited ? _addressError : null) ?? _draft.errorFor(McpField.url),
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
                      if (_picked.contains(name))
                        if (_entryError(name, raw) case final message?) AppText.error(message),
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
          if (_picked.isEmpty) AppText.error(l.mcpPickOne),
        ] else
          McpFields(draft: _draft, remote: _isRemote, busy: commandBusy, update: setState, showUrl: false),
      ],
    );
  }

  Widget _authSection() {
    final l = context.l10n;
    final origin = _httpsOrigin;
    final suggestions = origin == null
        ? <SecretInfo>[]
        : vaultChoices(_secrets, kind: 'api_token', fields: const ['token'], origins: [origin]);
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
              _tokenEdited = false;
              _auth = v;
              _secretId = null;
              if (v == 'token') _loadSuggestions();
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
          if (suggestions.isNotEmpty)
            TRSelect<String>.controlled(
              label: l.settingsVault,
              helperText: origin,
              presentation: TRSelectPresentation.adaptive(context),
              value: _secretId ?? '',
              enabled: !commandBusy,
              items: [
                TRSelectItem(value: '', label: l.mcpEnterToken),
                for (final entry in suggestions)
                  TRSelectItem(
                    value: entry.id,
                    label: entry.name,
                    description: [...entry.origins, entry.id].join(' · '),
                  ),
              ],
              onValueChange: (id) {
                if (id == null || !mounted || commandBusy || _httpsOrigin != origin) return;
                setState(() {
                  _token.clear();
                  _tokenEdited = false;
                  _secretId = id.isEmpty ? null : id;
                });
              },
            ),
          if (_secretId == null)
            TRTextField(
              label: l.mcpToken,
              controller: _token,
              errorText: _tokenEdited ? _tokenError : null,
              onChanged: (_) => setState(() => _tokenEdited = true),
              obscureText: true,
              maxLines: 1,
            ),
          TRTextField(inlineValue: true, label: l.mcpHeader, controller: _header, errorText: _headerError),
          TRTextField(
            inlineValue: true,
            label: l.mcpValue,
            helperText: l.mcpTokenReplacement('{token}'),
            controller: _scheme,
            errorText: _schemeError,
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
        dirty: dirty,
        valid: _valid,
        label: remote ? l.mcpAdd : l.commonSave,
        saveIcon: remote ? LucideIcons.plus : LucideIcons.save,
        save: _save,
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
                  TRFlowColumn.related(
                    children: [
                      _locationSection(),
                      if (_location == null) AppText.error(l.requestRequiredField(l.mcpWhere)),
                      AppText.support(l.mcpSharedScope),
                    ],
                  ),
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
  final edited = <McpField>{};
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
  }

  String? errorFor(McpField f) => errorField == f ? error : null;

  void fail(AppLocalizations l, ApiException e, {required bool test}) {
    final (sentence, field) = explainMcpError(l, e.message);
    error = sentence;
    errorField = field;
    errorDetail = e.message;
    failedTest = test && e.status == 400;
  }

  // Validation is derived from the live inputs, never stored in the API failure.
  static bool _invalidVariable(String key) =>
      !variableName.hasMatch(key) || key.toUpperCase().startsWith('ENVD_');

  Set<int> get badVariables => {
    for (final (i, row) in env.indexed)
      if ((row.first.trim().isNotEmpty || row.last.isNotEmpty) && _invalidVariable(row.first.trim())) i,
  };

  static Map<McpField, String> connectionErrors(
    AppLocalizations l, {
    required String name,
    String? url,
    String? command,
    required Iterable<String> variables,
    bool remote = false,
  }) {
    final errors = <McpField, String>{};
    if (name.trim().isEmpty) {
      errors[McpField.name] = l.mcpNameNeeded;
    } else if (!remote &&
        (utf8.encode(name).length > 128 || name.contains(RegExp(r'[\x00-\x1f\x7f-\x9f]')))) {
      errors[McpField.name] = l.mcpErrorName;
    }
    if (url != null) {
      final uri = Uri.tryParse(url);
      if (uri == null ||
          !['http', 'https'].contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.hasFragment ||
          url.contains(RegExp(r'\s')) ||
          uri.port > 65535) {
        errors[McpField.url] = l.mcpUrlNeeded;
      }
    } else {
      if (command == null || command.trim().isEmpty) errors[McpField.command] = l.mcpCommandNeeded;
      if (variables.any(_invalidVariable)) errors[McpField.variables] = l.mcpErrorVariables;
    }
    return errors;
  }

  Map<McpField, String> errors(AppLocalizations l, {bool remote = false}) => connectionErrors(
    l,
    name: name.text.trim(),
    remote: remote,
    url: remote || localUrl ? url.text.trim() : null,
    command: command.text,
    variables: [
      for (final row in env)
        if (row.first.trim().isNotEmpty || row.last.isNotEmpty) row.first.trim(),
    ],
  );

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
    final errors = draft.errors(l, remote: remote);
    String? inline(McpField field) =>
        draft.errorFor(field) ??
        (draft.edited.contains(field) || field == McpField.variables ? errors[field] : null);
    void edited(McpField field) => update(() {
      draft.edited.add(field);
      if (draft.errorField == field || draft.failedTest) draft.clearError();
    });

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
              errorText: inline(McpField.name),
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
                errorText: inline(McpField.url),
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
                errorText: inline(McpField.command),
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
            errorText: inline(McpField.variables),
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
                errorText: inline(McpField.folder),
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
