import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../mcp_connect.dart';
import '../session.dart';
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
  String? _access;
  bool _changingAccess = false;
  String? _error;
  String? _busy;
  int _seenVersion = 0;

  @override
  void initState() {
    super.initState();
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

  Future<void> _load() => _guard(() async {
    final servers = await _api.mcpServers();
    final access = await _api.mcpAccess();
    if (mounted) {
      setState(() {
        _servers = servers;
        _access = access;
        _error = null;
      });
    }
  });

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
    setState(() => _busy = id);
    await _guard(f);
    await _load();
    if (mounted) setState(() => _busy = null);
  }

  Future<void> _add() async {
    final added = await showTRDialog<McpServerInfo>(
      context: context,
      builder: (_) => _AddDialog(api: _api),
    );
    if (added == null) return;
    await _load();
    if (added.status == 'needs_auth' && added.auth == 'oauth' && mounted) {
      await _run(added.id, () async => signInMcp(_api, added.id));
    }
  }

  Future<void> _token(McpServerInfo s) async {
    final ok = await showTRDialog<bool>(
      context: context,
      builder: (_) => _TokenDialog(api: _api, server: s),
    );
    if (ok == true) await _load();
  }

  Future<void> _delete(McpServerInfo s) async {
    final ok = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text('Remove ${s.title}?'),
        description: const Text('Its tools disappear and its sign-in or token is deleted from the vault.'),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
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
        title: const Text('MCP services'),
        contentMaxWidth: pageMaxWidth,
        actions: [
          TRButton(
            intent: TRIntent.primary,
            leading: const Icon(LucideIcons.plus),
            onPressed: _add,
            child: const Text('Add server'),
          ),
        ],
      ),
      children: [
        const TRText(
          'Connect external tools using MCP. Sign-ins and tokens stay in the vault.',
          color: TRTextColor.muted,
        ),
        if (_error != null) ErrorAlert(_error!),
        Section(
          title: 'Let AGENT add services',
          description: 'You still choose whether to sign in or provide a token.',
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: _access == null
                ? const TRSpinner()
                : TRSwitch(
                    semanticLabel: 'Let AGENT add services',
                    checked: _access == 'manage',
                    disabled: _changingAccess,
                    onCheckedChange: (v) => _setAccess(v ? 'manage' : 'use'),
                  ),
          ),
        ),
        Section(
          title: 'Servers',
          child: servers == null
              ? const Center(child: TRSpinner())
              : servers.isEmpty
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: TRSpacing.medium),
                  child: TRText('No servers yet.', color: TRTextColor.muted),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (i, s) in servers.indexed) ...[
                      if (i > 0) const TRSeparator(),
                      _ServerRow(
                        key: ValueKey(s.id),
                        session: widget.session,
                        server: s,
                        busy: _busy == s.id,
                        onSignIn: () => _run(s.id, () async => signInMcp(_api, s.id)),
                        onToken: () => _token(s),
                        onRefresh: () => _run(s.id, () async => _api.refreshMcp(s.id)),
                        onToggle: (v) => _run(s.id, () async => _api.setMcpEnabled(s.id, v)),
                        onDelete: () => _delete(s),
                      ),
                    ],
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
      'connected' => ('${s.tools.length} tools', TRStatusVariant.success),
      'needs_auth' => (s.auth == 'oauth' ? 'Sign in needed' : 'Token needed', TRStatusVariant.warning),
      'disabled' => ('Off', TRStatusVariant.neutral),
      _ => ('Error', TRStatusVariant.danger),
    };
    final host = Uri.tryParse(s.url)?.host ?? s.url;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: TRSpacing.medium),
      child: Column(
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
                      [host, if (s.source == 'agent') 'added by the assistant'].join(' · '),
                      variant: TRTextVariant.bodySm,
                      color: TRTextColor.muted,
                      truncate: true,
                    ),
                  ],
                ),
              ),
              if (widget.busy) const TRSpinner(),
              TRSwitch(checked: s.enabled, onCheckedChange: widget.onToggle, semanticLabel: 'Use ${s.title}'),
              TRMenu.icon(
                icon: const Icon(LucideIcons.ellipsis),
                label: 'Options for ${s.title}',
                menuChildren: [
                  if (s.auth == 'oauth')
                    TRMenuItem(
                      leadingIcon: const Icon(LucideIcons.externalLink),
                      onPressed: widget.onSignIn,
                      child: Text(s.status == 'connected' ? 'Sign in again' : 'Sign in'),
                    ),
                  if (s.auth == 'token')
                    TRMenuItem(
                      leadingIcon: const Icon(LucideIcons.keyRound),
                      onPressed: widget.onToken,
                      child: const Text('Replace token'),
                    ),
                  TRMenuItem(
                    leadingIcon: const Icon(LucideIcons.refreshCw),
                    onPressed: widget.onRefresh,
                    child: const Text('Reload tools'),
                  ),
                  TRMenuItem(
                    leadingIcon: const Icon(LucideIcons.trash2),
                    onPressed: widget.onDelete,
                    child: const Text('Remove'),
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
                child: Text(s.auth == 'oauth' ? 'Sign in' : 'Enter token'),
              ),
            ),
          if (s.status == 'error' && s.lastError != null)
            TRText(s.lastError!, variant: TRTextVariant.bodySm, color: TRTextColor.danger),
          TRCollapsible(
            open: _showPermissions,
            onOpenChange: (v) => setState(() => _showPermissions = v),
            trigger: const Text('Permissions'),
            content: _showPermissions
                ? ServicePermissions(key: ValueKey(s.id), session: widget.session, server: s)
                : const SizedBox.shrink(),
          ),
          if (s.tools.isNotEmpty)
            TRCollapsible(
              open: _showTools,
              onOpenChange: (v) => setState(() => _showTools = v),
              trigger: TRText(
                'Tools (${s.tools.length})',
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
                        Row(
                          spacing: TRSpacing.small,
                          children: [
                            TRText(t.name, variant: TRTextVariant.code),
                            if (t.readOnly) const TRBadge(child: Text('read-only')),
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
      ),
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
      _token.clear();
      if (mounted) Navigator.pop(context, s);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return TRDialog(
      title: const Text('Add an MCP server'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          TRTextField(label: 'Name', controller: _title, placeholder: 'GitHub', autofocus: true),
          TRTextField(
            label: 'Server URL',
            controller: _url,
            placeholder: 'https://api.example.com/mcp',
            keyboardType: TextInputType.url,
          ),
          TRSelect<String>.controlled(
            label: 'Sign-in',
            width: double.infinity,
            value: _auth,
            items: const [
              TRSelectItem(value: 'oauth', label: 'Sign in with an account (OAuth)'),
              TRSelectItem(value: 'token', label: 'Access token or API key'),
              TRSelectItem(value: 'none', label: 'None'),
            ],
            onValueChange: (v) => setState(() => _auth = v ?? _auth),
          ),
          if (_auth == 'token') ...[
            TRTextField(label: 'Token', controller: _token, obscureText: true, maxLines: 1),
            Row(
              // Top-aligned so the fields line up although only the second
              // carries helper text.
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: TRSpacing.small,
              children: [
                Expanded(
                  child: TRTextField(label: 'Header', controller: _header),
                ),
                Expanded(
                  child: TRTextField(label: 'Value', controller: _scheme, helperText: '{token} is replaced.'),
                ),
              ],
            ),
          ],
          if (_auth == 'oauth')
            const TRText(
              'After adding, a sign-in window opens. Your account stays connected; tokens are kept in the vault.',
              variant: TRTextVariant.bodySm,
              color: TRTextColor.muted,
            ),
          if (_error != null) ErrorAlert(_error!),
        ],
      ),
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: TRSpacing.small,
        children: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TRButton(
            intent: TRIntent.primary,
            loading: _busy,
            onPressed: _busy ? null : _submit,
            child: const Text('Add'),
          ),
        ],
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
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final s = await widget.api.setMcpToken(widget.server.id, _token.text.trim());
      _token.clear();
      if (s.status != 'connected') throw ApiException(0, s.lastError ?? 'The token was not accepted.');
      if (mounted) Navigator.pop(context, true);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => TRDialog(
    title: Text('Token for ${widget.server.title}'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: TRSpacing.large,
      children: [
        TRTextField(
          label: 'Token',
          controller: _token,
          obscureText: true,
          maxLines: 1,
          autofocus: true,
          helperText: 'Saved in the vault; it is never shown again.',
          onSubmitted: (_) => _submit(),
        ),
        if (_error != null) ErrorAlert(_error!),
      ],
    ),
    actions: Row(
      mainAxisAlignment: MainAxisAlignment.end,
      spacing: TRSpacing.small,
      children: [
        TRButton(
          appearance: TRAppearance.ghost,
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        TRButton(
          intent: TRIntent.primary,
          loading: _busy,
          onPressed: _busy ? null : _submit,
          child: const Text('Save'),
        ),
      ],
    ),
  );
}
