import '../resource_actions.dart';
import '../action_roles.dart';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';

import '../command_lane.dart';
import '../core_client.dart';
import '../editor.dart';
import '../live_resources.dart';
import '../loading.dart';
import '../mcp_connect.dart';
import '../mcp_entries.dart';
import '../queries.dart';
import '../router.dart';
import '../session.dart';
import '../demo/demo_session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart';
import 'agent_permissions.dart';
import 'mcp_editor.dart';
import 'permission_editor.dart' show permissionKey;
import 'settings_page.dart' show SettingsCategory, SettingsUp;

/// Shared reads and writes for the list and the detail page. Internet services
/// live on the server; commands live in the environment that runs them.
mixin _McpData<T extends StatefulWidget> on State<T>, CommandLane<T>, ResourceActions<T>, LiveResources<T> {
  CoreApi get api => session.api;
  List<McpServerInfo>? servers;
  List<EnvInfo>? envs;
  List<McpEntry>? get entries {
    final s = servers, e = envs;
    return s == null || e == null ? null : mcpEntries(s, e);
  }

  void startWatching() {
    envs = session.queries.peek(Queries.envs);
    servers = session.queries.peek(Queries.mcpServers);
    watchResources(session, {'mcp', 'envs'}, () async {
      if (commandBusy || refreshing) throw const RetryResource();
      await load();
      if (readFailed) throw const RetryResource();
    });
    load();
  }

  Future<void> load() => refreshParts((version) async {
    await Future.wait([
      readPart(version, () => session.queries.fetch(Queries.envs), (value) => envs = value),
      readPart(version, () => session.queries.fetch(Queries.mcpServers), (value) => servers = value),
      loadMore(version),
    ]);
    if (current(version)) loaded();
  });
  Future<void> loadMore(int version) async {}
  void loaded() {}
  Future<void> reload() => reconcile(load);

  Future<bool> run(String id, Future<void> Function() f) => writeResource(id, () async {
    await f();
    if (!mounted) return;
    session.queries.invalidate([Queries.envs, Queries.mcpServers]);
    await load();
  });

  Future<void> setEnabled(McpEntry e, bool on) => run(e.id, () async {
    if (e.server case final s?) {
      await api.setMcpEnabled(s.id, on);
      return;
    }
    final env = e.env!.name;
    final raw = Map<String, dynamic>.from((await api.envMcp(env)).servers[e.name] as Map? ?? {});
    if (on) {
      raw.remove('enabled');
    } else {
      raw['enabled'] = false;
    }
    // A failing server stays on with its error instead of refusing the switch.
    await api.updateEnvMcp(env, set: {e.name: raw}, allowErrors: true);
  });

  Future<void> retry(McpEntry e) => run(e.id, () async {
    if (e.server case final s?) {
      await api.refreshMcp(s.id);
    } else {
      await api.updateEnvMcp(e.env!.name, refresh: [e.name]);
    }
  });

  Future<void> signIn(McpEntry e) => run(e.id, () async => signInMcp(api, e.server!.id));

  Future<void> replaceToken(McpEntry e) => writeResource(
    e.id,
    () async {
      session.queries.invalidate([Queries.mcpServers]);
      await load();
    },
    confirm: () async =>
        await showTREditor<bool>(
          context: context,
          builder: (_) => _TokenDialog(api: api, server: e.server!),
        ) ==
        true,
  );
}

String mcpLocation(AppLocalizations l, McpEntry e) {
  if (e.env case final env?) {
    final system = env.wsl != null
        ? 'WSL'
        : switch (env.os) {
            'windows' => 'Windows',
            'macos' => 'macOS',
            'linux' => 'Linux',
            _ => '',
          };
    return system.isEmpty || env.displayName.toLowerCase().contains(system.toLowerCase())
        ? env.displayName
        : '${env.displayName} · $system';
  }
  final url = e.server!.url;
  return Uri.tryParse(url)?.host.nonEmpty ?? url;
}

extension on String {
  String? get nonEmpty => isEmpty ? null : this;
}

/// Short badge text for states that need a look; none for the normal state.
(String, TRStatusVariant)? mcpBadge(AppLocalizations l, McpEntry e) => switch (e.state) {
  McpState.attention => (
    e.server?.auth == 'oauth' ? l.mcpSignInNeeded : l.mcpTokenNeeded,
    TRStatusVariant.warning,
  ),
  McpState.error => (l.mcpError, TRStatusVariant.danger),
  McpState.unavailable => (l.mcpUnavailable, TRStatusVariant.neutral),
  McpState.checking => (l.mcpChecking, TRStatusVariant.info),
  _ => null,
};

/// Settings → MCP: every service in one list, wherever it runs.
class McpSettings extends StatefulWidget {
  const McpSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<McpSettings> createState() => _McpSettingsState();
}

class _McpSettingsState extends State<McpSettings>
    with CommandLane, ResourceActions, LiveResources, _McpData {
  @override
  AppSession get session => widget.session;
  String? _access;
  static final _accessKey = Object();
  int _accessVersion = 0;
  bool get _changingAccess => commandActive(_accessKey);
  final _search = TextEditingController();
  bool _searching = false;
  String _query = '';
  String _filter = 'all';

  @override
  void initState() {
    super.initState();
    _access = session.queries.peek(Queries.mcpAccess);
    startWatching();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Future<void> loadMore(int version) {
    final before = _accessVersion;
    bool valid() => !_changingAccess && _accessVersion == before;
    return readPart(
      version,
      () => session.queries.fetch(Queries.mcpAccess),
      (value) => _access = value,
      valid: valid,
    );
  }

  @override
  void loaded() => session.onScenario(context, 'mcp.filter', () => setState(() => _filter = 'attention'));

  Future<void> _setAccess(String access) => writeResource(_accessKey, () async {
    await api.setMcpAccess(access);
    if (!mounted) return;
    session.queries.invalidate([Queries.mcpAccess]);
    setState(() {
      _accessVersion++;
      _access = access;
    });
  });

  void _add() => context.go(Routes.detail(SettingsCategory.mcp, 'new'));

  bool _matches(McpEntry e) {
    final keep = switch (_filter) {
      'attention' => e.needsAttention,
      'remote' => !e.isLocal,
      final f when f.startsWith('env:') => e.env?.name == f.substring(4),
      _ => true,
    };
    if (!keep || _query.isEmpty) return keep;
    return [
      e.title,
      e.name,
      mcpLocation(context.l10n, e),
      ...e.toolNames,
    ].any((t) => t.toLowerCase().contains(_query));
  }

  TRNavigationRow _row(McpEntry e) {
    final l = context.l10n;
    final badge = mcpBadge(l, e);
    final description = [
      mcpLocation(l, e),
      if (e.state == McpState.connected) l.mcpToolCount(e.toolCount),
    ].join(' · ');
    return TRNavigationRow(
      key: ValueKey(e.id),
      leading: Icon(e.isLocal ? LucideIcons.squareTerminal : LucideIcons.globe),
      // The status follows the name, so rows with and without one keep the
      // same two lines on a phone; the place and tool count stay on one line.
      label: badge == null
          ? Text(e.title)
          : Wrap(
              spacing: TRLayoutGap.inline,
              runSpacing: TRLayoutGap.caption,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(e.title),
                if (badge case (final text, final variant))
                  TRBadge(variant: variant, uiSize: TRVisualSize.md, child: Text(text)),
              ],
            ),
      description: Text(description, maxLines: 1, overflow: TextOverflow.ellipsis),
      disclosure: false,
      onPressed: () => context.go(Routes.detail(SettingsCategory.mcp, e.id)),
      trailing: TRSwitch(
        checked: e.enabled,
        disabled: !e.manageable || commandActive(e.id),
        onCheckedChange: (v) => setEnabled(e, v),
        semanticLabel: l.commonUse(e.title),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final all = entries;
    final filters = {
      'all': l.mcpFilterAll,
      'attention': l.mcpFilterAttention,
      'remote': l.mcpInternet,
      for (final e in envs ?? const <EnvInfo>[])
        if (all?.any((x) => x.env?.name == e.name) ?? false) 'env:${e.name}': e.displayName,
    };
    if (!filters.containsKey(_filter)) _filter = 'all';
    final shown = all?.where(_matches).toList();
    final create = CollectionCreate(l.mcpAddServer, _add);
    return SettingsPage(
      pattern: Collection(create: create),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.mcp),
      error: error,
      retry: reload,
      tools: all?.isEmpty == true && !_searching
          ? null
          : BrowseTools(
              controller: _search,
              placeholder: l.mcpSearch,
              searching: _searching,
              toggle: () => setState(() => _searching = !_searching),
              changed: (v) => setState(() => _query = v.trim().toLowerCase()),
              filter: BrowseTools.choices(
                label: l.mcpFilter,
                items: filters,
                value: _filter,
                change: (v) => setState(() => _filter = v ?? 'all'),
                enabled: all != null,
              ),
            ),
      children: [
        if (_access != null || error == null)
          TRSettingsGroup(
            children: [
              if (_access == null)
                TRNavigationRow.staticContent(
                  label: Text(l.mcpLetUnumAddServices),
                  description: Text(l.mcpYouStillChooseWhetherToSignIn),
                  trailing: const LoadingRegion(child: loadingSwitch),
                )
              else
                TRNavigationRow.toggle(
                  label: Text(l.mcpLetUnumAddServices),
                  description: Text(l.mcpYouStillChooseWhetherToSignIn),
                  checked: _access == 'manage',
                  onChanged: _changingAccess ? null : (v) => _setAccess(v ? 'manage' : 'use'),
                ),
            ],
          ),
        ...settingsCollection(
          items: all == null ? null : shown,
          error: error,
          skeleton: const LoadingRows(
            disclosure: false,
            settings: true,
            statusBadge: true,
            description: true,
            leading: Icon(LucideIcons.globe),
            trailing: loadingSwitch,
          ),
          empty: all == null || all.isEmpty
              ? create.empty(description: l.mcpNoServersYet)
              : SettingsEmptyState.clearFilters(
                  l.mcpNoMatches,
                  description: _query.isEmpty
                      ? l.mcpFilterAll
                      : _filter == 'all'
                      ? l.filesClear
                      : l.searchClear,
                  clear: () => setState(() {
                    _search.clear();
                    _query = '';
                    _filter = 'all';
                  }),
                ),
          content: (rows) => [
            TRSettingsGroup(children: [for (final e in rows) _row(e)]),
          ],
        ),
      ],
    );
  }
}

/// `/settings/mcp/<id>`: `new` adds a service. Commands use `<env>~<name>`.
class McpPage extends StatelessWidget {
  const McpPage({required this.session, required this.id, super.key});
  final AppSession session;
  final String id;
  @override
  Widget build(BuildContext context) => id == 'new'
      ? McpEditor(session: session, leading: const SettingsUp())
      : McpDetail(session: session, id: id, leading: const SettingsUp());
}

class McpDetail extends StatefulWidget {
  const McpDetail({required this.session, required this.id, this.leading, super.key});
  final AppSession session;
  final String id;
  final Widget? leading;
  @override
  State<McpDetail> createState() => _McpDetailState();
}

/// Everything saved with the service is one draft. Signing in, replacing the
/// token, reloading tools and removing the service act at once.
class _McpDetailState extends State<McpDetail>
    with CommandLane, ResourceActions, LiveResources, _McpData, SettingsEditorController {
  @override
  AppSession get session => widget.session;
  LocalMcpConfig? _config;
  ToolPolicy? _policy;

  /// Unsaved choices; null follows the saved value.
  bool? _enabled;
  ({Map<String, String> base, Map<String, String> rules})? _rules;

  /// The connection of an environment's service, and the entry it was read from.
  final _draft = McpDraft();
  Map<String, dynamic>? _source;
  String _initial = '';
  static final _saveKey = Object();
  String? _saveError;

  String? get _localName => McpEntry.parseId(widget.id)?.$2;
  Map<String, dynamic>? get _raw => switch (_config?.servers[_localName]) {
    final Map raw => Map<String, dynamic>.from(raw),
    _ => null,
  };
  bool _savedEnabled(McpEntry e) => switch (_raw) {
    final raw? => raw['enabled'] != false,
    null => e.enabled,
  };
  bool get _connectionDirty => _source != null && _draft.snapshot != _initial;
  bool _enabledDirty(McpEntry e) => _enabled != null && _enabled != _savedEnabled(e);

  @override
  bool get saving => commandActive(_saveKey);
  @override
  bool get dirty => switch (_entry) {
    final e? => _enabledDirty(e) || _rules != null || _connectionDirty,
    null => false,
  };

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.mcp);
    _policy = session.queries.peek(Queries.policy);
    for (final c in _draft.controllers) {
      c.addListener(_changed);
    }
    startWatching();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  /// Refreshes never touch fields that are being edited.
  void _setConfig(LocalMcpConfig? config) {
    _config = config;
    final raw = _raw;
    if (raw == null || _connectionDirty) return;
    _source = raw;
    _draft
      ..name.text = _localName!
      ..fill(raw);
    _initial = _draft.snapshot;
  }

  @override
  Future<void> loadMore(int version) async {
    final local = McpEntry.parseId(widget.id);
    if (local == null) {
      return readPart(version, () => session.queries.fetch(Queries.policy), (value) => _policy = value);
    }
    try {
      final config = await api.envMcp(local.$1);
      if (current(version)) setState(() => _setConfig(config));
    } on ApiException catch (e) {
      if (!current(version)) return;
      // Offline or older environments still show their last known state.
      if (e.unauthorized) await session.unauthorized();
      if (current(version)) setState(() => _setConfig(null));
    }
  }

  McpEntry? get _entry => entries?.where((e) => e.id == widget.id).firstOrNull;

  Future<void> _remove(McpEntry e) async {
    final removed = await run(e.id, () async {
      if (e.server case final s?) {
        await api.deleteMcp(s.id);
      } else {
        await api.updateEnvMcp(e.env!.name, remove: [e.name]);
      }
    });
    if (removed && mounted && widget.id == e.id && !readFailed) {
      releaseDraft();
      context.go(Routes.settingsCategory(SettingsCategory.mcp));
    }
  }

  String get _prefix => 'service:${widget.id}:';
  Map<String, String> _scope(Map<String, String> rules) => {
    for (final e in rules.entries)
      if (permissionKey(e.key).startsWith(_prefix)) e.key: e.value,
  };
  Map<String, String> _withScope(Map<String, String> rules, Map<String, String> scope) => {
    for (final e in rules.entries)
      if (!permissionKey(e.key).startsWith(_prefix)) e.key: e.value,
    ...scope,
  };

  /// [shown] are the rules the permission page started from.
  void _editRules(Map<String, String> shown, Map<String, String> next) => setState(() {
    final base = _rules?.base ?? _scope(shown);
    final rules = _scope(next);
    _rules = mapEquals(rules, base) ? null : (base: base, rules: rules);
  });

  /// Replaces only this service's rules in the latest policy. Rules changed
  /// elsewhere since they were read are a conflict, not a merge.
  Future<void> _saveRules() async {
    final edit = _rules;
    if (edit == null) return;
    final conflict = context.l10n.draftConflict;
    for (var attempt = 0; ; attempt++) {
      var latest = await session.queries.fresh(Queries.policy);
      final current = _scope(latest.rules);
      // A lost response may have hidden an earlier success of the same save.
      if (!mapEquals(current, edit.rules)) {
        if (!mapEquals(current, edit.base)) throw ApiException(409, conflict);
        try {
          latest = await api.savePolicy(latest.change(rules: _withScope(latest.rules, edit.rules)));
        } on ApiException catch (e) {
          // A rejected revision is a plain 400: retry only if it did move.
          if (attempt > 0 || e.status != 400) rethrow;
          if ((await session.queries.fresh(Queries.policy)).revision == latest.revision) rethrow;
          continue;
        }
        session.queries.invalidate([Queries.policy, Queries.policyTools]);
      }
      if (!mounted) return;
      setState(() {
        _policy = latest;
        _rules = null;
      });
      return;
    }
  }

  Future<void> _saveRemote(McpEntry e) async {
    final on = _enabledDirty(e) ? _enabled : null;
    Future<void> toggle() async {
      final saved = await api.setMcpEnabled(e.id, on!);
      session.queries.invalidate([Queries.mcpServers, Queries.policyTools]);
      if (!mounted) return;
      setState(() {
        servers = [for (final s in servers!) s.id == saved.id ? saved : s];
        _enabled = null;
      });
    }

    // Two requests: a failure between them must not leave the service on
    // with rules the user meant to replace.
    if (on == false) await toggle();
    if (!mounted) return;
    await _saveRules();
    if (!mounted) return;
    if (on == true) await toggle();
  }

  /// Returns the name it is saved under.
  Future<String> _saveLocal(McpEntry e, {required bool anyway}) async {
    final l = context.l10n;
    final env = e.env!.name;
    final latest = await api.envMcp(env);
    final raw = switch (latest.servers[e.name]) {
      final Map raw => Map<String, dynamic>.from(raw),
      _ => throw ApiException(404, l.mcpNotFound),
    };
    final edited = _connectionDirty;
    final name = edited ? _draft.name.text.trim() : e.name;
    if (name != e.name && latest.servers.containsKey(name)) throw ApiException(409, l.mcpNameTaken);
    _draft.disabled = !(_enabledDirty(e) ? _enabled! : raw['enabled'] != false);
    var next = {...raw}..remove('enabled');
    if (_draft.disabled) next['enabled'] = false;
    if (edited) {
      next = _draft.config(raw);
      if (!McpDraft.sameConnection(raw, _source!) && !McpDraft.sameConnection(raw, next)) {
        throw ApiException(409, l.draftConflict);
      }
    }
    final remove = [if (name != e.name) e.name];
    final LocalMcpConfig config;
    if (anyway || (edited && _draft.disabled)) {
      if (!latest.supportsDisabledSave) throw ApiException(409, l.mcpDisabledUnsupported);
      next['enabled'] = false;
      config = await api.saveDisabledMcp(env, set: {name: next}, remove: remove);
    } else {
      // Only the switch changed: a failing server stays on with its error.
      config = await api.updateEnvMcp(env, set: {name: next}, remove: remove, allowErrors: !edited);
    }
    session.queries.invalidate([Queries.envs]);
    if (!mounted) return name;
    setState(() {
      _initial = _draft.snapshot;
      _enabled = null;
      if (name == e.name) _setConfig(config);
    });
    return name;
  }

  Future<void> _save({bool anyway = false}) async {
    final e = _entry;
    if (e == null || !dirty || commandBusy) return;
    final l = context.l10n;
    final owner = session;
    if (_connectionDirty && _draft.errors(l).isNotEmpty) return;
    String? name;
    await runCommand(
      () async {
        try {
          if (e.isLocal) {
            name = await _saveLocal(e, anyway: anyway);
          } else {
            await _saveRemote(e);
            name = e.name;
          }
          if (mounted && name == e.name) await load();
        } on ApiException catch (error) {
          if (error.unauthorized) {
            await owner.unauthorized();
          } else if (mounted) {
            setState(() {
              if (e.isLocal && _connectionDirty && error.status == 400) {
                _draft.fail(l, error, test: true);
              } else {
                _saveError = error.message;
              }
            });
          }
        }
      },
      key: _saveKey,
      onStart: () {
        _saveError = null;
        _draft.clearError();
      },
      onFinish: () => _draft.reveal(context),
    );
    if (!mounted || name == null) return;
    TRToast.show(context, message: l.instructionsSaved, variant: TRStatusVariant.success);
    if (name != e.name) {
      releaseDraft();
      context.go(Routes.detail(SettingsCategory.mcp, McpEntry.localId(e.env!.name, name!)));
    }
  }

  /// One sentence and at most one action for the current state.
  Widget? _status(McpEntry e) {
    final l = context.l10n;
    final working = commandBusy;
    TRButton action(String label, IconData icon, VoidCallback onPressed) => TRButton(
      appearance: AppAction.alternative,
      leading: Icon(icon),
      loading: commandRunning(e.id),
      onPressed: working ? null : onPressed,
      child: Text(label),
    );
    switch (e.connection) {
      case McpState.attention:
        final oauth = e.server?.auth == 'oauth';
        return TRAlert(
          variant: TRStatusVariant.warning,
          title: Text(oauth ? l.mcpSignInNeeded : l.mcpTokenNeeded),
          description: Text(oauth ? l.mcpSignInHint : l.mcpTokenHint),
          actions: [
            oauth
                ? action(l.authSignIn, LucideIcons.externalLink, () => signIn(e))
                : action(l.mcpEnterToken, LucideIcons.keyRound, () => replaceToken(e)),
          ],
        );
      case McpState.error:
        final raw = e.error ?? '';
        final (sentence, _) = explainMcpError(l, raw);
        return TRAlert(
          variant: TRStatusVariant.danger,
          title: Text(l.mcpCouldNotConnect),
          description: TRFlowColumn.related(
            mainAxisSize: MainAxisSize.max,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(sentence),
              if (raw.isNotEmpty)
                TRDisclosureButton(label: Text(l.mcpShowDetails), content: AppText.selectableCode(raw)),
            ],
          ),
          actions: [
            if (e.manageable && !_connectionDirty)
              action(l.mcpTryAgain, LucideIcons.refreshCw, () => retry(e)),
          ],
        );
      case McpState.unavailable:
        return TRAlert(
          title: Text(l.mcpUnavailable),
          description: Text(l.mcpUnavailableHint(e.env!.displayName)),
        );
      case McpState.checking:
        return TRAlert(variant: TRStatusVariant.info, title: Text(l.mcpChecking));
      case McpState.connected || McpState.off:
        if (e.legacy) return TRAlert(title: Text(l.mcpLegacyHint(e.env!.displayName)));
        if (_config case final c? when !c.writable) return TRAlert(title: Text(l.mcpReadOnlyHint));
        return null;
    }
  }

  /// Tests the saved connection. It never turns the service on.
  Future<void> _check(McpEntry e) async {
    await retry(e);
    final now = _entry;
    if (!mounted || now == null || error != null) return;
    final l = context.l10n;
    switch (now.connection) {
      case McpState.connected:
        TRToast.show(context, message: l.mcpFoundTools(now.toolCount), variant: TRStatusVariant.success);
      case McpState.off when now.isLocal:
        // An older envd skips services that are off.
        TRToast.show(context, message: l.mcpCheckNeedsUpdate, variant: TRStatusVariant.warning);
      default: // The page shows the problem.
    }
  }

  TRNavigationRow _checkRow(McpEntry e) => TRNavigationRow(
    label: Text(context.l10n.mcpCheck),
    description: Text(context.l10n.mcpCheckHint),
    disclosure: false,
    // Save tests an edited connection itself.
    onPressed: commandBusy || _connectionDirty ? null : () => _check(e),
  );

  List<Widget> _connection(McpEntry e) {
    final l = context.l10n;
    Widget info(String label, String value) =>
        TRNavigationRow.staticContent(label: Text(label), description: AppText.selectableDetail(value));
    final working = commandBusy;
    if (e.server case final s?) {
      return [
        info(l.mcpWhere, l.mcpInternet),
        info(l.mcpServerURL, s.url),
        info(l.mcpSignIn, switch (s.auth) {
          'oauth' => l.mcpAuthAccount,
          'token' => l.mcpAuthKey,
          _ => l.mcpAuthNone,
        }),
        if (s.auth == 'oauth' && s.connection == 'connected')
          TRNavigationRow(
            label: Text(l.mcpSignInAgain),
            disclosure: false,
            onPressed: working ? null : () => signIn(e),
          ),
        if (s.auth == 'token' && s.connection != 'needs_auth')
          TRNavigationRow(label: Text(l.mcpReplaceToken), onPressed: working ? null : () => replaceToken(e)),
        if (s.connection != 'needs_auth') _checkRow(e),
      ];
    }
    final raw = _raw;
    final args = [for (final a in raw?['args'] as List? ?? const []) '$a'];
    final variables = (raw?['env'] as Map? ?? const {}).keys.join(', ');
    return [
      info(l.mcpWhere, e.env!.displayName),
      if (raw != null && raw['url'] is String) info(l.mcpServerURL, raw['url'] as String),
      if (raw != null && raw['command'] is String)
        info(l.mcpCommand, [raw['command'] as String, ...args].map(_quote).join(' ')),
      if (variables.isNotEmpty) info(l.mcpVariables, variables),
      if (raw != null && raw['cwd'] is String) info(l.mcpFolder, raw['cwd'] as String),
    ];
  }

  static String _quote(String s) =>
      s.isEmpty || s.contains(RegExp(r'''[\s"']''')) ? '"${s.replaceAll('"', r'\"')}"' : s;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final e = _entry;
    if (e == null) {
      final loading = entries == null && error == null;
      return SettingsPage(
        pattern: loading
            ? Editing(dirty: false, valid: false, label: l.commonSave, busy: false, save: null)
            : const Detail(),
        leading: widget.leading,
        heading: SettingsHeading.secondary(McpEntry.parseId(widget.id)?.$2 ?? l.settingsMcp),
        error: error,
        retry: reload,
        children: [
          if (loading)
            LoadingRegion(
              child: TRFlowColumn.group(
                children: [
                  AppText.support(l.mcpUseServiceHint),
                  TRSettingsGroup(
                    children: [
                      TRNavigationRow.staticContent(label: Text(l.mcpUseService), trailing: loadingSwitch),
                    ],
                  ),
                ],
              ),
            )
          else if (error == null)
            SettingsEmptyState(l.mcpNotFound),
        ],
      );
    }
    final status = _status(e);
    final working = commandBusy;
    final writable = e.manageable && (_config?.writable ?? true);
    final enabled = _enabled ?? _savedEnabled(e);
    // Keep an unsaved connection on screen if its environment goes offline.
    final editable = e.isLocal && (writable && _raw != null || _connectionDirty);
    final policy = _policy;
    final rules = policy == null ? null : _withScope(policy.rules, _rules?.rules ?? _scope(policy.rules));
    return SettingsPage(
      pattern: writable || dirty
          ? Editing(
              dirty: dirty,
              valid: !working && (!_connectionDirty || _draft.errors(l).isEmpty),
              label: l.commonSave,
              busy: saving,
              save: working || !dirty ? null : _save,
            )
          : const Detail(),
      leading: widget.leading,
      heading: SettingsHeading.secondary(e.title),
      error: _saveError ?? error,
      // A failed save is never replayed by a read.
      retry: _saveError == null ? reload : null,
      children: [
        ?status,
        TRFlowColumn.group(
          children: [
            TRSettingsGroup(
              children: [
                TRNavigationRow.toggle(
                  label: Text(l.mcpUseService),
                  description: Text(l.mcpUseServiceHint),
                  checked: enabled,
                  onChanged: !writable || working
                      ? null
                      : (v) => setState(() => _enabled = v == _savedEnabled(e) ? null : v),
                ),
                if (e.state == McpState.connected && e.toolNames.isNotEmpty)
                  TRNavigationRow(
                    label: Text(l.mcpToolsLabel),
                    description: Text(l.mcpToolCount(e.toolNames.length)),
                    onPressed: () => context.go('${GoRouterState.of(context).matchedLocation}/tools'),
                  )
                else if (e.state == McpState.connected)
                  TRNavigationRow.staticContent(
                    label: Text(l.mcpToolsLabel),
                    description: Text(e.toolCount == 0 ? l.mcpEmptyTools : l.mcpToolCount(e.toolCount)),
                  ),
              ],
            ),
          ],
        ),

        if (e.server case final s? when s.tools.isNotEmpty && (policy != null || error == null))
          TRFlowColumn.group(
            children: [
              AppText.support(l.mcpPermissionsHint),
              PermissionLinks(
                session: session,
                service: s,
                policy: policy?.change(rules: rules),
                disabled: policy == null || working,
                ownerDirty: () => dirty,
                onDraft: (next) => _editRules(policy!.rules, next),
              ),
            ],
          ),
        if (editable) ...[
          Section(
            title: l.mcpConnection,
            child: McpFields(
              draft: _draft,
              busy: working,
              update: setState,
              leading: TRNavigationRow.staticContent(
                label: Text(l.mcpWhere),
                description: AppText.selectableDetail(mcpLocation(l, e)),
              ),
            ),
          ),
          McpSaveNotice(
            draft: _draft,
            hint: enabled
                ? l.mcpStepTestHint
                : _config?.supportsDisabledSave == true
                ? l.mcpSaveAnyway
                : l.mcpDisabledUnsupported,
            busy: working,
            saveAnyway: _config?.supportsDisabledSave == true ? () => _save(anyway: true) : null,
          ),
          if (writable && _raw != null) TRSettingsGroup(children: [_checkRow(e)]),
        ] else
          Section.list(title: l.mcpConnection, children: _connection(e)),
        if (e.manageable && (_config?.writable ?? true))
          SettingsDangerZone(
            busy: working || dirty,
            actions: [
              (
                label: l.commonRemove,
                title: l.mcpRemovePrompt(e.title),
                description: e.isLocal
                    ? l.mcpRemoveLocalHint(e.env!.displayName)
                    : l.mcpItsToolsDisappearAndItsSignIn,
                confirmed: () => _remove(e),
              ),
            ],
          ),
      ],
    );
  }
}

class _TokenDialog extends StatefulWidget {
  const _TokenDialog({required this.api, required this.server});

  final CoreApi api;
  final McpServerInfo server;

  @override
  State<_TokenDialog> createState() => _TokenDialogState();
}

class _TokenDialogState extends State<_TokenDialog> with CommandLane, EditorSubmission {
  final _token = TextEditingController();

  @override
  void dispose() {
    _token.clear();
    _token.dispose();
    super.dispose();
  }

  @override
  String? validateSubmission() =>
      _token.text.trim().isEmpty ? context.l10n.requestRequiredField(context.l10n.mcpToken) : null;

  @override
  Future<void> writeSubmission() async {
    final server = await widget.api.setMcpToken(widget.server.id, _token.text.trim());
    if (!mounted) return;
    _token.clear();
    if (server.connection != 'connected') {
      throw ApiException(0, server.lastError ?? currentMessages.requestTheTokenWasNotAccepted);
    }
  }

  @override
  Widget build(BuildContext context) => AppEditor(
    title: Text(context.l10n.mcpTokenFor(widget.server.title)),
    content: TRFlowColumn.group(
      children: [
        AppText.support(context.l10n.mcpSavedInTheVaultItIsNever),
        TRSettingsForm(
          children: [
            TRTextField(
              label: context.l10n.mcpToken,
              controller: _token,
              obscureText: true,
              maxLines: 1,
              autofocus: true,
              onEditingComplete: _token.clearComposing,
              onSubmitted: (_) => submit(),
            ),
            if (submissionError case final message?) ErrorAlert(message),
          ],
        ),
      ],
    ),
    busy: submitting,
    fields: {_token: ''},
    primaryAction: submitAction(context.l10n.commonSave),
  );
}

/// A child route keeps the parent editor mounted, including unsaved changes.
class McpToolsPage extends StatefulWidget {
  const McpToolsPage({required this.session, required this.id, super.key});
  final AppSession session;
  final String id;
  @override
  State<McpToolsPage> createState() => _McpToolsPageState();
}

class _McpToolsPageState extends State<McpToolsPage>
    with CommandLane, ResourceActions, LiveResources, _McpData {
  @override
  AppSession get session => widget.session;
  final _search = TextEditingController();
  bool _searching = false;
  String _query = '';
  @override
  void initState() {
    super.initState();
    startWatching();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final e = entries?.where((x) => x.id == widget.id).firstOrNull;
    final descriptions = <String, String>{
      if (e?.server case final server?)
        for (final t in server.tools)
          t.name: [if (t.readOnly) l.commonReadOnly, if (t.description.isNotEmpty) t.description].join(' · '),
    };
    final names = e?.toolNames
        .where((name) => '$name ${descriptions[name] ?? ''}'.toLowerCase().contains(_query))
        .toList();
    return SettingsPage(
      pattern: const Detail(),
      leading: const SettingsUp(),
      heading: SettingsHeading.secondary(
        e == null ? l.mcpToolsLabel : l.mcpToolsHeading('${e.toolNames.length}'),
      ),
      error: error,
      retry: reload,
      tools: BrowseTools(
        controller: _search,
        placeholder: l.mcpSearchTools,
        searching: _searching,
        toggle: () => setState(() => _searching = !_searching),
        changed: (v) => setState(() => _query = v.trim().toLowerCase()),
      ),
      children: [
        if (entries == null && error == null)
          const LoadingRows(settings: true)
        else if (e == null && error == null)
          SettingsEmptyState(l.mcpNotFound)
        else if (e != null && e.state != McpState.connected)
          SettingsEmptyState(l.mcpNoTools)
        else if (e != null && names != null && names.isEmpty)
          SettingsEmptyState(_query.isEmpty ? l.mcpEmptyTools : l.mcpNoToolMatches)
        else if (e != null && names != null)
          Section.list(
            title: e.title,
            children: [
              for (final name in names)
                TRNavigationRow.staticContent(
                  label: Text(name),
                  description: (descriptions[name] ?? '').isEmpty ? null : Text(descriptions[name]!),
                ),
            ],
          ),
      ],
    );
  }
}
