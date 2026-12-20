import '../queries.dart';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../editor.dart';
import '../mcp_connect.dart';
import '../session.dart';
import '../demo/demo_session.dart';
import '../loading.dart';
import '../widgets.dart';
import 'policy_page.dart';

/// Settings → MCP: whether the assistant may add services (top) and the
/// connected services (below).
class McpSettings extends StatefulWidget {
  const McpSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<McpSettings> createState() => _McpSettingsState();
}

class _McpSettingsState extends State<McpSettings> {
  late final CoreApi _api = widget.session.api;
  List<McpServerInfo>? _servers;
  List<EnvInfo> _envs = const [];
  String? _access;
  bool _changingAccess = false;
  String? _error;
  final _busy = <String>{};
  int _seenVersion = 0;

  @override
  void initState() {
    super.initState();
    _envs = widget.session.queries.peek(Queries.envs) ?? const [];
    _servers = widget.session.queries.peek(Queries.mcpServers);
    _access = widget.session.queries.peek(Queries.mcpAccess);

    _seenVersion = widget.session.mcpVersion;
    widget.session.addListener(_onSession);
    _load();
  }

  @override
  void dispose() {
    widget.session.removeListener(_onSession);
    super.dispose();
  }

  void _onSession() {
    if (widget.session.mcpVersion != _seenVersion) {
      _seenVersion = widget.session.mcpVersion;
      _load();
    }
  }

  Future<void> _guard(Future<void> Function() f) async {
    try {
      await f();
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
        return;
      }
      if (mounted) setState(() => _error = e.message);
    }
  }

  Future<void> _load() async {
    if (_error != null) setState(() => _error = null);
    await Future.wait([
      _guard(() async {
        final envs = await widget.session.queries.fetch(Queries.envs);
        if (mounted) setState(() => _envs = envs);
      }),
      _guard(() async {
        final rows = await widget.session.queries.fetch(Queries.mcpServers);
        if (mounted) {
          setState(() => _servers = rows);
          widget.session.onScenario(context, 'mcp.create', _add);
        }
      }),
      _guard(() async {
        final access = await widget.session.queries.fetch(Queries.mcpAccess);
        if (mounted) setState(() => _access = access);
      }),
    ]);
  }

  Future<void> _setAccess(String access) => _guard(() async {
    if (_changingAccess) return;
    setState(() => _changingAccess = true);
    try {
      await _api.setMcpAccess(access);
      if (mounted) setState(() => _access = access);
    } finally {
      if (mounted) setState(() => _changingAccess = false);
    }
  });

  Future<void> _run(String id, Future<void> Function() f) async {
    if (!mounted || _busy.contains(id)) return;
    setState(() {
      _busy.add(id);
      _error = null;
    });
    try {
      await _guard(() async {
        await f();
        if (mounted) await _load();
      });
    } finally {
      if (mounted) setState(() => _busy.remove(id));
    }
  }

  Future<void> _add() async {
    final added = await showTREditor<McpServerInfo>(
      context: context,
      builder: (_) => _AddDialog(api: _api),
    );
    if (added == null || !mounted) return;
    await _load();
    if (added.status == 'needs_auth' && added.auth == 'oauth' && mounted) {
      await _run(added.id, () async => signInMcp(_api, added.id));
    }
  }

  Future<void> _token(McpServerInfo s) async {
    final ok = await showTREditor<bool>(
      context: context,
      builder: (_) => _TokenDialog(api: _api, server: s),
    );
    if (ok == true && mounted) await _load();
  }

  Future<void> _delete(McpServerInfo s) async {
    final ok = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text(context.l10n.mcpRemovePrompt(s.title.toString())),
        description: Text(context.l10n.mcpItsToolsDisappearAndItsSignIn),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.commonRemove),
          ),
        ],
      ),
    );
    if (ok == true) await _run(s.id, () => _api.deleteMcp(s.id));
  }

  @override
  Widget build(BuildContext context) {
    final servers = _servers;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(context.l10n.settingsMcp),
        contentMaxWidth: pageMaxWidth,
        paneActions: [
          TRPaneAction(
            intent: TRIntent.primary,
            icon: LucideIcons.plus,
            onPressed: _add,
            label: context.l10n.mcpAddServer,
          ),
        ],
      ),
      children: [
        TRText(context.l10n.mcpConnectExternalToolsUsingMCPSignIns, color: TRTextColor.muted),
        if (_error != null) ...[
          ErrorAlert(_error!),
          TRButton(onPressed: _load, child: Text(context.l10n.routerRetry)),
        ],
        if (_access != null || _error == null)
          TRSettingsGroup(
            children: [
              if (_access == null)
                TRNavigationRow.staticContent(
                  label: Text(context.l10n.mcpLetUnumAddServices),
                  description: Text(context.l10n.mcpYouStillChooseWhetherToSignIn),
                  trailing: const LoadingRegion(child: loadingSwitch),
                )
              else
                TRNavigationRow.toggle(
                  label: Text(context.l10n.mcpLetUnumAddServices),
                  description: Text(context.l10n.mcpYouStillChooseWhetherToSignIn),
                  checked: _access == 'manage',
                  onChanged: _changingAccess ? null : (v) => _setAccess(v ? 'manage' : 'use'),
                ),
            ],
          ),
        if (servers == null && _error == null)
          const LoadingRegion(
            child: LoadingIdentities(icon: Icon(LucideIcons.plug), actions: [loadingSwitch, loadingMenu]),
          )
        else if (servers != null && servers.isEmpty)
          TRSettingsGroup(
            children: [
              TRNavigationRow(
                label: Text(context.l10n.mcpAddServer),
                description: Text(context.l10n.mcpNoServersYet),
                onPressed: _add,
              ),
            ],
          )
        else if (servers != null)
          Section(
            title: context.l10n.mcpServers,
            child: TRSettingsForm(
              children: [
                for (final s in servers)
                  _ServerRow(
                    key: ValueKey(s.id),
                    session: widget.session,
                    server: s,
                    busy: _busy.contains(s.id),
                    onSignIn: () => _run(s.id, () async => signInMcp(_api, s.id)),
                    onToken: () => _token(s),
                    onRefresh: () => _run(s.id, () async => _api.refreshMcp(s.id)),
                    onToggle: (v) => _run(s.id, () async => _api.setMcpEnabled(s.id, v)),
                    onDelete: () => _delete(s),
                  ),
              ],
            ),
          ),
        for (final env in _envs)
          if (env.mcpTools.isNotEmpty)
            TRNavigationSection(
              label: Semantics(header: true, child: Text('${context.l10n.localMcp} · ${env.name}')),
              child: TRSettingsGroup(
                children: [
                  for (final entry in env.mcpTools.entries)
                    TRNavigationRow.staticContent(
                      leading: const Icon(LucideIcons.plug),
                      label: Text(entry.key),
                      description: Text(entry.value.join(', ')),
                    ),
                ],
              ),
            ),
      ],
    );
  }
}

class _ServerRow extends StatefulWidget {
  final AppSession session;
  const _ServerRow({
    super.key,
    required this.session,
    required this.server,
    required this.busy,
    required this.onSignIn,
    required this.onToken,
    required this.onRefresh,
    required this.onToggle,
    required this.onDelete,
  });

  final McpServerInfo server;
  final bool busy;
  final VoidCallback onSignIn;
  final VoidCallback onToken;
  final VoidCallback onRefresh;
  final ValueChanged<bool> onToggle;
  final VoidCallback onDelete;

  @override
  State<_ServerRow> createState() => _ServerRowState();
}

class _ServerRowState extends State<_ServerRow> {
  bool _showTools = false;
  bool _showPermissions = false;

  @override
  Widget build(BuildContext context) {
    final s = widget.server;
    final (badge, variant) = switch (s.status) {
      'connected' => (context.l10n.mcpToolCount(s.tools.length.toString()), TRStatusVariant.success),
      'needs_auth' => (
        s.auth == 'oauth' ? context.l10n.mcpSignInNeeded : context.l10n.mcpTokenNeeded,
        TRStatusVariant.warning,
      ),
      'disabled' => (context.l10n.mcpOff, TRStatusVariant.neutral),
      _ => (context.l10n.mcpError, TRStatusVariant.danger),
    };
    final host = Uri.tryParse(s.url)?.host ?? s.url;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: TRSpacing.small,
      children: [
        Row(
          spacing: TRSpacing.medium,
          children: [
            Icon(LucideIcons.plug, color: context.tinyrackTheme.textMuted),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: TRSpacing.extraSmall,
                children: [
                  Wrap(
                    spacing: TRSpacing.small,
                    runSpacing: TRSpacing.extraSmall,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      TRText(s.title),
                      TRBadge(variant: variant, child: Text(badge)),
                    ],
                  ),
                  TRText(
                    [host, if (s.source == 'agent') context.l10n.mcpAddedByUnum].join(' · '),
                    variant: TRTextVariant.bodySm,
                    color: TRTextColor.muted,
                    truncate: true,
                  ),
                ],
              ),
            ),
            if (widget.busy)
              const TRSpinner()
            else
              TRSwitch(
                checked: s.enabled,
                onCheckedChange: widget.onToggle,
                semanticLabel: context.l10n.commonUse(s.title.toString()),
              ),
            if (!widget.busy)
              TRMenu.icon(
                icon: const Icon(LucideIcons.ellipsis),
                label: context.l10n.commonOptions(s.title.toString()),
                menuChildren: [
                  if (s.auth == 'oauth')
                    TRMenuItem(
                      leadingIcon: const Icon(LucideIcons.externalLink),
                      onPressed: widget.onSignIn,
                      child: Text(
                        s.status == 'connected' ? context.l10n.mcpSignInAgain : context.l10n.authSignIn,
                      ),
                    ),
                  if (s.auth == 'token')
                    TRMenuItem(
                      leadingIcon: const Icon(LucideIcons.keyRound),
                      onPressed: widget.onToken,
                      child: Text(context.l10n.mcpReplaceToken),
                    ),
                  TRMenuItem(
                    leadingIcon: const Icon(LucideIcons.refreshCw),
                    onPressed: widget.onRefresh,
                    child: Text(context.l10n.mcpReloadTools),
                  ),
                  TRMenuItem(
                    leadingIcon: const Icon(LucideIcons.trash2),
                    onPressed: widget.onDelete,
                    child: Text(context.l10n.commonRemove),
                  ),
                ],
              ),
          ],
        ),
        if (s.status == 'needs_auth' && !widget.busy)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TRButton(
              appearance: TRAppearance.outline,
              leading: Icon(s.auth == 'oauth' ? LucideIcons.externalLink : LucideIcons.keyRound),
              onPressed: s.auth == 'oauth' ? widget.onSignIn : widget.onToken,
              child: Text(s.auth == 'oauth' ? context.l10n.authSignIn : context.l10n.mcpEnterToken),
            ),
          ),
        if (s.status == 'error' && s.lastError != null)
          TRText(s.lastError!, variant: TRTextVariant.bodySm, color: TRTextColor.danger),
        TRCollapsible(
          embedded: true,
          open: _showPermissions,
          onOpenChange: (v) => setState(() => _showPermissions = v),
          trigger: Text(context.l10n.settingsPolicy),
          content: _showPermissions
              ? ServicePermissions(key: ValueKey(s.id), session: widget.session, server: s)
              : const SizedBox.shrink(),
        ),
        if (s.tools.isNotEmpty)
          TRCollapsible(
            embedded: true,
            open: _showTools,
            onOpenChange: (v) => setState(() => _showTools = v),
            trigger: TRText(
              context.l10n.mcpToolsHeading(s.tools.length.toString()),
              variant: TRTextVariant.bodySm,
              color: TRTextColor.muted,
            ),
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.small,
              children: [
                for (final t in s.tools)
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: TRSpacing.small,
                        runSpacing: TRSpacing.extraSmall,
                        children: [
                          TRText(t.name, variant: TRTextVariant.code),
                          if (t.readOnly) TRBadge(child: Text(context.l10n.commonReadOnly)),
                        ],
                      ),
                      if (t.description.isNotEmpty)
                        TRText(t.description, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
                    ],
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _AddDialog extends StatefulWidget {
  const _AddDialog({required this.api});

  final CoreApi api;

  @override
  State<_AddDialog> createState() => _AddDialogState();
}

class _AddDialogState extends State<_AddDialog> {
  final _title = TextEditingController();
  final _url = TextEditingController();
  final _token = TextEditingController();
  final _header = TextEditingController(text: 'Authorization');
  final _scheme = TextEditingController(text: 'Bearer {token}');
  String _auth = 'oauth';
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _token.clear();
    for (final c in [_title, _url, _token, _header, _scheme]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final s = await widget.api.addMcpServer(
        title: _title.text.trim(),
        url: _url.text.trim(),
        auth: _auth,
        token: _auth == 'token' ? _token.text.trim() : null,
        header: _auth == 'token' ? _header.text.trim() : null,
        scheme: _auth == 'token' ? _scheme.text.trim() : null,
      );
      if (!mounted) return;
      _token.clear();
      Navigator.pop(context, s);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppEditor(
      title: Text(context.l10n.mcpAddAnMCPServer),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          TRSettingsForm(
            children: [
              TRTextField(
                label: context.l10n.commonName,
                controller: _title,
                textInputAction: TextInputAction.next,
                placeholder: 'GitHub',
                autofocus: true,
              ),
              TRTextField(
                label: context.l10n.mcpServerURL,
                controller: _url,
                placeholder: 'https://api.example.com/mcp',
                keyboardType: TextInputType.url,
                onChanged: (_) => _token.clear(),
              ),
            ],
          ),
          TRSettingsForm(
            children: [
              TRSelect<String>.controlled(
                presentation: TRSelectPresentation.adaptive(context),
                label: context.l10n.mcpSignIn,
                width: double.infinity,
                value: _auth,
                items: [
                  TRSelectItem(value: 'oauth', label: context.l10n.mcpSignInWithAnAccountOAuth),
                  TRSelectItem(value: 'token', label: context.l10n.mcpAccessTokenOrAPIKey),
                  TRSelectItem(value: 'none', label: context.l10n.mcpNone),
                ],
                onValueChange: (v) {
                  if (v != null && v != _auth) {
                    setState(() {
                      _token.clear();
                      _auth = v;
                    });
                  }
                },
              ),
              if (_auth == 'token') ...[
                TRTextField(
                  label: context.l10n.mcpToken,
                  controller: _token,
                  textInputAction: TextInputAction.next,
                  obscureText: true,
                  maxLines: 1,
                ),
                TRTextField(
                  label: context.l10n.mcpHeader,
                  controller: _header,
                  textInputAction: TextInputAction.next,
                ),
                TRTextField(
                  label: context.l10n.mcpValue,
                  controller: _scheme,
                  helperText: context.l10n.mcpTokenReplacement('{token}'),
                ),
              ],
            ],
          ),
          if (_auth == 'oauth')
            TRText(
              context.l10n.mcpAfterAddingASignInWindowOpens,
              variant: TRTextVariant.bodySm,
              color: TRTextColor.muted,
            ),
          if (_error != null) ErrorAlert(_error!),
        ],
      ),

      busy: _busy,
      changed: _auth != 'oauth',
      fields: {_title: '', _url: '', _token: '', _header: 'Authorization', _scheme: 'Bearer {token}'},
      primaryAction: TRButton(
        intent: TRIntent.primary,
        loading: _busy,
        onPressed: _busy ? null : _submit,
        child: Text(context.l10n.environmentsAdd),
      ),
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
    title: Text(context.l10n.mcpTokenFor(widget.server.title.toString())),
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
