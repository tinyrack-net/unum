import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';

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
import '../widgets.dart';
import 'mcp_editor.dart';
import 'policy_page.dart';
import 'settings_page.dart' show SettingsCategory, SettingsUp;

/// Shared reads and writes for the list and the detail page. Internet services
/// live on the server; commands live in the environment that runs them.
mixin _McpData<T extends StatefulWidget> on State<T>, LiveResources<T> {
  AppSession get session;
  CoreApi get api => session.api;
  List<McpServerInfo>? servers;
  List<EnvInfo>? envs;
  String? error;
  final busy = <String>{};

  List<McpEntry>? get entries {
    final s = servers, e = envs;
    return s == null || e == null ? null : mcpEntries(s, e);
  }

  void startWatching() {
    envs = session.queries.peek(Queries.envs);
    servers = session.queries.peek(Queries.mcpServers);
    watchResources(session, {'mcp', 'envs'}, () async {
      if (busy.isNotEmpty || _loading) throw const RetryResource();
      await load();
      if (error != null) throw const RetryResource();
    });
    load();
  }

  Future<void> guard(Future<void> Function() f) async {
    try {
      await f();
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await session.unauthorized();
        return;
      }
      if (mounted) setState(() => error = e.message);
    }
  }

  int _readVersion = 0;
  bool _loading = false;
  Future<void> load() async {
    if (error != null) setState(() => error = null);
    final version = ++_readVersion;
    _loading = true;
    try {
      await Future.wait([
        guard(() async {
          final rows = await session.queries.fetch(Queries.envs);
          if (mounted && version == _readVersion) setState(() => envs = rows);
        }),
        guard(() async {
          final rows = await session.queries.fetch(Queries.mcpServers);
          if (mounted && version == _readVersion) setState(() => servers = rows);
        }),
        loadMore(version),
      ]);
    } finally {
      if (version == _readVersion) _loading = false;
    }
    if (mounted && version == _readVersion) loaded();
  }

  Future<void> loadMore(int version) async {}
  bool current(int version) => mounted && version == _readVersion;
  void loaded() {}

  Future<void> run(String id, Future<void> Function() f) async {
    if (!mounted || busy.contains(id)) return;
    setState(() {
      busy.add(id);
      error = null;
    });
    try {
      await guard(() async {
        await f();
        session.queries.invalidate([Queries.envs, Queries.mcpServers]);
        if (mounted) await load();
      });
    } finally {
      if (mounted) setState(() => busy.remove(id));
    }
  }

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

  Future<void> replaceToken(McpEntry e) async {
    final ok = await showTREditor<bool>(
      context: context,
      builder: (_) => _TokenDialog(api: api, server: e.server!),
    );
    if (ok == true && mounted) {
      session.queries.invalidate([Queries.mcpServers]);
      await load();
    }
  }
}

String mcpLocation(AppLocalizations l, McpEntry e) {
  if (e.env case final env?) return env.displayName;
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

class _McpSettingsState extends State<McpSettings> with LiveResources, _McpData {
  @override
  AppSession get session => widget.session;
  String? _access;
  bool _changingAccess = false;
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
    final before = _access;
    return guard(() async {
      final access = await session.queries.fetch(Queries.mcpAccess);
      if (current(version) && !_changingAccess && _access == before) setState(() => _access = access);
    });
  }

  @override
  void loaded() => session.onScenario(context, 'mcp.filter', () => setState(() => _filter = 'attention'));

  Future<void> _setAccess(String access) => guard(() async {
    if (_changingAccess) return;
    setState(() => _changingAccess = true);
    try {
      await api.setMcpAccess(access);
      if (mounted) setState(() => _access = access);
    } finally {
      if (mounted) setState(() => _changingAccess = false);
    }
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
      if (e.server?.source == 'agent') l.mcpAddedByUnum,
    ].join(' · ');
    return TRNavigationRow(
      key: ValueKey(e.id),
      leading: Icon(e.isLocal ? LucideIcons.squareTerminal : LucideIcons.globe),
      // The status follows the name, so rows with and without one keep the
      // same two lines on a phone; the place and tool count stay on one line.
      label: badge == null
          ? Text(e.title)
          : Wrap(
              spacing: TRSpacing.small,
              runSpacing: TRSpacing.extraSmall,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(e.title),
                if (badge case (final text, final variant)) TRBadge(variant: variant, child: Text(text)),
              ],
            ),
      description: Text(description, maxLines: 1, overflow: TextOverflow.ellipsis),
      disclosure: false,
      onPressed: () => context.go(Routes.detail(SettingsCategory.mcp, e.id)),
      trailing: busy.contains(e.id)
          ? const TRSpinner()
          : TRSwitch(
              checked: e.enabled,
              disabled: !e.manageable,
              onCheckedChange: (v) => setEnabled(e, v),
              semanticLabel: l.commonUse(e.title),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final all = entries;
    final shown = all?.where(_matches).toList();
    final filters = {
      'all': l.mcpFilterAll,
      'attention': l.mcpFilterAttention,
      'remote': l.mcpInternet,
      for (final e in envs ?? const <EnvInfo>[])
        if (all?.any((x) => x.env?.name == e.name) ?? false) 'env:${e.name}': e.displayName,
    };
    if (!filters.containsKey(_filter)) _filter = 'all';
    return SettingsPage(
      pattern: Collection(create: (label: l.mcpAddServer, invoke: _add)),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.mcp),
      error: error,
      retry: load,
      tools: BrowseTools(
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
        ...settingsCollection(
          items: all == null ? null : shown,
          error: error,
          skeleton: const LoadingRows(
            settings: true,
            description: true,
            leading: Icon(LucideIcons.globe),
            trailing: loadingSwitch,
          ),
          empty: all == null || all.isEmpty
              ? SettingsEmptyState.action(l.mcpAddServer, description: l.mcpNoServersYet, onPressed: _add)
              : SettingsEmptyState(l.mcpNoMatches),
          content: (rows) => [
            TRSettingsGroup(children: [for (final e in rows) _row(e)]),
          ],
        ),
        if (_access != null || error == null)
          Section(
            title: l.mcpAdvanced,
            child: TRSettingsGroup(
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

class _McpDetailState extends State<McpDetail> with LiveResources, _McpData {
  @override
  AppSession get session => widget.session;
  LocalMcpConfig? _config;
  bool _permissions = false;

  @override
  void initState() {
    super.initState();
    startWatching();
  }

  @override
  Future<void> loadMore(int version) async {
    final local = McpEntry.parseId(widget.id);
    if (local == null) return;
    try {
      final config = await api.envMcp(local.$1);
      if (current(version)) setState(() => _config = config);
    } on ApiException catch (e) {
      // Offline or older environments still show their last known state.
      if (e.unauthorized) await session.unauthorized();
      if (current(version)) setState(() => _config = null);
    }
  }

  McpEntry? get _entry => entries?.where((e) => e.id == widget.id).firstOrNull;

  Future<void> _remove(McpEntry e) async {
    await run(e.id, () async {
      if (e.server case final s?) {
        await api.deleteMcp(s.id);
      } else {
        await api.updateEnvMcp(e.env!.name, remove: [e.name]);
      }
    });
    if (mounted && error == null) context.go(Routes.settingsCategory(SettingsCategory.mcp));
  }

  /// One sentence and at most one action for the current state.
  Widget? _status(McpEntry e) {
    final l = context.l10n;
    final working = busy.contains(e.id);
    TRButton action(String label, IconData icon, VoidCallback onPressed) => TRButton(
      appearance: TRAppearance.outline,
      leading: Icon(icon),
      loading: working,
      onPressed: working ? null : onPressed,
      child: Text(label),
    );
    switch (e.state) {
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
          description: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: TRSpacing.small,
            children: [
              Text(sentence),
              if (raw.isNotEmpty)
                TRCollapsible(
                  embedded: true,
                  trigger: Text(l.mcpShowDetails),
                  content: TRText.selectable(raw, variant: TRTextVariant.code),
                ),
            ],
          ),
          actions: [if (e.manageable) action(l.mcpTryAgain, LucideIcons.refreshCw, () => retry(e))],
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

  List<Widget> _connection(McpEntry e) {
    final l = context.l10n;
    Widget info(String label, String value) => TRNavigationRow.staticContent(
      label: Text(label),
      description: TRText.selectable(value, variant: TRTextVariant.bodySm),
    );
    if (e.server case final s?) {
      return [
        info(l.mcpWhere, l.mcpInternet),
        info(l.mcpServerURL, s.url),
        info(l.mcpSignIn, switch (s.auth) {
          'oauth' => l.mcpAuthAccount,
          'token' => l.mcpAuthKey,
          _ => l.mcpAuthNone,
        }),
        if (s.auth == 'oauth' && s.status == 'connected')
          TRNavigationRow(label: Text(l.mcpSignInAgain), onPressed: () => signIn(e)),
        if (s.auth == 'token' && s.status != 'needs_auth')
          TRNavigationRow(label: Text(l.mcpReplaceToken), onPressed: () => replaceToken(e)),
        if (s.status == 'connected')
          TRNavigationRow(label: Text(l.mcpReloadTools), disclosure: false, onPressed: () => retry(e)),
      ];
    }
    final raw = _config?.servers[e.name];
    final args = raw is Map ? [for (final a in raw['args'] as List? ?? const []) '$a'] : const <String>[];
    final variables = raw is Map ? (raw['env'] as Map? ?? const {}).keys.join(', ') : '';
    return [
      info(l.mcpWhere, e.env!.displayName),
      if (raw is Map && raw['url'] is String) info(l.mcpServerURL, raw['url'] as String),
      if (raw is Map && raw['command'] is String)
        info(l.mcpCommand, [raw['command'] as String, ...args].map(_quote).join(' ')),
      if (variables.isNotEmpty) info(l.mcpVariables, variables),
      if (raw is Map && raw['cwd'] is String) info(l.mcpFolder, raw['cwd'] as String),
      if (e.manageable && _config?.writable == true && raw is Map)
        TRNavigationRow(
          label: Text(l.mcpEditSettings),
          onPressed: () => context.go('${Routes.detail(SettingsCategory.mcp, e.id)}/edit'),
        ),
    ];
  }

  static String _quote(String s) =>
      s.isEmpty || s.contains(RegExp(r'''[\s"']''')) ? '"${s.replaceAll('"', r'\"')}"' : s;

  Widget _tools(McpEntry e) {
    final l = context.l10n;
    final tools = e.server?.tools;
    if (e.toolNames.isEmpty) {
      // Same divided group as a loaded list, so the note reads as the list's
      // only row rather than as a label for the page.
      return Section.list(
        title: l.mcpToolsHeading('0'),
        children: [TRNavigationRow.staticContent(label: Text(l.mcpNoTools))],
      );
    }
    return Section.list(
      title: l.mcpToolsHeading('${e.toolNames.length}'),
      children: [
        if (tools != null)
          for (final t in tools)
            TRNavigationRow.staticContent(
              label: Text(t.name),
              description: t.description.isEmpty ? null : Text(t.description),
              trailing: t.readOnly ? TRBadge(child: Text(l.commonReadOnly)) : null,
            )
        else
          for (final name in e.toolNames) TRNavigationRow.staticContent(label: Text(name)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final e = _entry;
    if (e == null) {
      final loading = entries == null && error == null;
      return SettingsPage(
        pattern: const Detail(),
        leading: widget.leading,
        heading: SettingsHeading.secondary(McpEntry.parseId(widget.id)?.$2 ?? l.settingsMcp),
        error: error,
        retry: load,
        children: [
          if (loading)
            const LoadingRegion(
              child: LoadingRows(settings: true, widths: [.5], description: true, trailing: loadingSwitch),
            )
          else if (error == null)
            SettingsEmptyState(l.mcpNotFound),
        ],
      );
    }
    final status = _status(e);
    return SettingsPage(
      pattern: const Detail(),
      leading: widget.leading,
      heading: SettingsHeading.secondary(e.title),
      error: error,
      retry: load,
      children: [
        ?status,
        TRSettingsGroup(
          children: [
            TRNavigationRow.toggle(
              label: Text(l.mcpUseService),
              description: Text(l.mcpUseServiceHint),
              checked: e.enabled,
              onChanged: !e.manageable || busy.contains(e.id) ? null : (v) => setEnabled(e, v),
            ),
          ],
        ),
        _tools(e),
        if (e.server case final s? when s.tools.isNotEmpty)
          Semantics(
            container: true,
            explicitChildNodes: true,
            child: TRCollapsible(
              embedded: true,
              open: _permissions,
              onOpenChange: (v) => setState(() => _permissions = v),
              trigger: Text(l.settingsPolicy),
              description: Text(l.mcpPermissionsHint),
              content: _permissions
                  ? ServicePermissions(key: ValueKey(s.id), session: session, server: s)
                  : const SizedBox.shrink(),
            ),
          ),
        Section.list(title: l.mcpConnection, children: _connection(e)),
        if (e.manageable && (_config?.writable ?? true))
          SettingsDangerZone(
            busy: busy.contains(e.id),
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

class _TokenDialogState extends State<_TokenDialog> {
  final _token = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _token.clear();
    _token.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final s = await widget.api.setMcpToken(widget.server.id, _token.text.trim());
      if (!mounted) return;
      _token.clear();
      if (s.status != 'connected') {
        throw ApiException(0, s.lastError ?? currentMessages.requestTheTokenWasNotAccepted);
      }
      if (mounted) Navigator.pop(context, true);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AppEditor(
    title: Text(context.l10n.mcpTokenFor(widget.server.title)),
    content: TRSettingsForm(
      children: [
        TRTextField(
          label: context.l10n.mcpToken,
          controller: _token,
          obscureText: true,
          maxLines: 1,
          autofocus: true,
          helperText: context.l10n.mcpSavedInTheVaultItIsNever,
          onEditingComplete: _token.clearComposing,
          onSubmitted: (_) => _submit(),
        ),
        if (_error != null) ErrorAlert(_error!),
      ],
    ),
    busy: _busy,
    fields: {_token: ''},
    primaryAction: TRButton(
      intent: TRIntent.primary,
      loading: _busy,
      onPressed: _busy ? null : _submit,
      child: Text(context.l10n.commonSave),
    ),
  );
}
