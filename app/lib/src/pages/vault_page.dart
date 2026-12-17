import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../widgets.dart';

/// Settings → Vault. Lists stored credentials by name and site only. A value
/// can be replaced or deleted, never shown.
class VaultSettings extends StatefulWidget {
  const VaultSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<VaultSettings> createState() => _VaultSettingsState();
}

class _VaultSettingsState extends State<VaultSettings> {
  late final CoreApi _api = widget.session.api;
  List<SecretInfo>? _secrets;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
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
    final s = await _api.secrets();
    if (mounted) {
      setState(() {
        _secrets = s;
        _error = null;
      });
    }
  });

  Future<void> _delete(SecretInfo s) async {
    final ok = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text('Delete ${s.name}?'),
        description: Text(
          'The assistant can no longer use this credential for ${_host(s.origin)}. '
          'It will ask you again when it needs it.',
        ),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _guard(() async {
      await _api.deleteSecret(s.id);
      await _load();
      if (mounted) snack(context, 'Deleted ${s.name}.');
    });
  }

  Future<void> _replace(SecretInfo s) async {
    final changed = await showTRDialog<bool>(
      context: context,
      builder: (_) => _ReplaceDialog(api: _api, secret: s),
    );
    if (changed == true) {
      await _load();
      if (mounted) snack(context, 'Updated ${s.name}.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final secrets = _secrets;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: const Text('Vault'),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        const TRText(
          'Sign-ins and tokens the assistant uses on your behalf, and the sign-in state its browser '
          'keeps between sessions. They are sealed on the server: the assistant can use them but '
          'never read them, and this page never shows them. Delete a saved browser sign-in to sign '
          'the browser out of that site.',
          color: TRTextColor.muted,
        ),
        if (_error != null) ErrorAlert(_error!),
        Section(
          title: 'Stored credentials',
          description: 'Added when the assistant asks you to sign in or connect a service.',
          child: secrets == null
              ? const Center(child: TRSpinner())
              : secrets.isEmpty
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: TRSpacing.medium),
                  child: TRText('Nothing stored yet.', color: TRTextColor.muted),
                )
              : Column(
                  children: [
                    for (final (i, s) in secrets.indexed) ...[
                      if (i > 0) const TRSeparator(),
                      _SecretRow(secret: s, onReplace: () => _replace(s), onDelete: () => _delete(s)),
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

String _host(String origin) => Uri.tryParse(origin)?.host ?? origin;

String _ago(DateTime t) {
  final d = DateTime.now().difference(t);
  if (d.inMinutes < 1) return 'just now';
  if (d.inHours < 1) return '${d.inMinutes} min ago';
  if (d.inDays < 1) return '${d.inHours} h ago';
  return '${d.inDays} d ago';
}

class _SecretRow extends StatelessWidget {
  const _SecretRow({required this.secret, required this.onReplace, required this.onDelete});

  final SecretInfo secret;
  final VoidCallback onReplace;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final s = secret;
    final kind = switch (s.kind) {
      'login' => 'Sign-in',
      'api_token' => 'API token',
      'o_auth' => 'Connected account',
      'browser_state' => 'Saved browser sign-in',
      _ => s.kind,
    };
    final used = s.kind == 'browser_state'
        ? 'updated ${_ago(s.updatedAt)}'
        : s.lastUsedAt == null
        ? 'never used'
        : 'used ${_ago(s.lastUsedAt!)}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: TRSpacing.medium),
      child: Row(
        spacing: TRSpacing.medium,
        children: [
          Icon(switch (s.kind) {
            'login' => LucideIcons.keyRound,
            'o_auth' => LucideIcons.link,
            'browser_state' => LucideIcons.cookie,
            _ => LucideIcons.keySquare,
          }, color: context.tinyrackTheme.textMuted),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: TRSpacing.extraSmall,
              children: [
                Row(
                  spacing: TRSpacing.small,
                  children: [
                    Flexible(child: TRText(s.name, truncate: true)),
                    TRBadge(child: Text(kind)),
                  ],
                ),
                TRText(
                  '${_host(s.origin)} · $used',
                  variant: TRTextVariant.bodySm,
                  color: TRTextColor.muted,
                  truncate: true,
                ),
              ],
            ),
          ),
          TRMenu.icon(
            icon: const Icon(LucideIcons.ellipsis),
            label: 'Options for ${s.name}',
            menuChildren: [
              if (s.kind != 'o_auth' && s.kind != 'browser_state')
                TRMenuItem(
                  leadingIcon: const Icon(LucideIcons.refreshCw),
                  onPressed: onReplace,
                  child: const Text('Replace'),
                ),
              TRMenuItem(
                leadingIcon: const Icon(LucideIcons.trash2),
                onPressed: onDelete,
                child: const Text('Delete'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Enters new values for an existing secret. Fields start empty: the stored
/// values are never sent to the app.
class _ReplaceDialog extends StatefulWidget {
  const _ReplaceDialog({required this.api, required this.secret});

  final CoreApi api;
  final SecretInfo secret;

  @override
  State<_ReplaceDialog> createState() => _ReplaceDialogState();
}

class _ReplaceDialogState extends State<_ReplaceDialog> {
  late final Map<String, TextEditingController> _fields = {
    for (final f in widget.secret.fields) f: TextEditingController(),
  };
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    for (final c in _fields.values) {
      c.clear();
      c.dispose();
    }
    super.dispose();
  }

  static String _label(String field) => switch (field) {
    'username' => 'Username or email',
    'password' => 'Password',
    'totp' => 'One-time code secret (TOTP)',
    'token' => 'API token',
    _ => field,
  };

  static bool _masked(String field) => !const {'username', 'email', 'user'}.contains(field);

  Future<void> _submit() async {
    final values = {
      for (final e in _fields.entries)
        if (e.value.text.isNotEmpty) e.key: e.value.text,
    };
    if (values.isEmpty) {
      setState(() => _error = 'Enter at least one value.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.replaceSecret(widget.secret, values);
      if (mounted) Navigator.pop(context, true);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      for (final c in _fields.values) {
        c.clear();
      }
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return TRDialog(
      title: Text('Replace ${widget.secret.name}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          TRText(
            'Enter new values for ${_host(widget.secret.origin)}. The old values are replaced; they are never shown.',
            variant: TRTextVariant.bodySm,
            color: TRTextColor.muted,
          ),
          for (final (i, f) in widget.secret.fields.indexed)
            TRTextField(
              label: _label(f),
              controller: _fields[f],
              obscureText: _masked(f),
              maxLines: 1,
              autofocus: i == 0,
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
            child: const Text('Replace'),
          ),
        ],
      ),
    );
  }
}
