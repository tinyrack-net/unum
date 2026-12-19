import '../queries.dart';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../loading.dart';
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
    _secrets = widget.session.queries.peek(Queries.secrets);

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
    if (_error != null) setState(() => _error = null);
    final s = await widget.session.queries.fetch(Queries.secrets);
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
        title: Text(context.l10n.commonDeletePrompt(s.name.toString())),
        description: Text(context.l10n.vaultDeleteConsequences(_host(s.origin).toString())),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.commonDelete),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _guard(() async {
      await _api.deleteSecret(s.id);
      await _load();
      if (mounted) snack(context, context.l10n.vaultDeleted(s.name.toString()));
    });
  }

  Future<void> _replace(SecretInfo s) async {
    final changed = await showTRDialog<bool>(
      context: context,
      builder: (_) => _ReplaceDialog(api: _api, secret: s),
    );
    if (changed == true) {
      await _load();
      if (mounted) snack(context, context.l10n.vaultUpdated(s.name.toString()));
    }
  }

  @override
  Widget build(BuildContext context) {
    final secrets = _secrets;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(context.l10n.settingsVault),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        TRText(context.l10n.vaultSignInsAndTokensTheAssistantUses, color: TRTextColor.muted),
        if (_error != null) ErrorAlert(_error!),
        Section(
          title: context.l10n.vaultStoredCredentials,
          description: context.l10n.vaultAddedWhenTheAssistantAsksYouTo,
          child: secrets == null
              ? _error != null
                    ? TRButton(onPressed: _load, child: Text(context.l10n.routerRetry))
                    : const LoadingRegion(child: LoadingIdentities(icon: Icon(LucideIcons.keyRound)))
              : secrets.isEmpty
              ? Padding(
                  padding: EdgeInsets.symmetric(vertical: TRSpacing.medium),
                  child: TRText(context.l10n.vaultNothingStoredYet, color: TRTextColor.muted),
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

class _SecretRow extends StatelessWidget {
  const _SecretRow({required this.secret, required this.onReplace, required this.onDelete});

  final SecretInfo secret;
  final VoidCallback onReplace;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final s = secret;
    final kind = switch (s.kind) {
      'login' => context.l10n.mcpSignIn,
      'api_token' => context.l10n.vaultAPIToken,
      'o_auth' => context.l10n.vaultConnectedAccount,
      'browser_state' => context.l10n.vaultSavedBrowserSignIn,
      _ => s.kind,
    };
    final used = s.kind == 'browser_state'
        ? context.l10n.vaultUpdatedAt(context.l10n.relativeTime(s.updatedAt))
        : s.lastUsedAt == null
        ? context.l10n.vaultNeverUsed
        : context.l10n.vaultUsedAt(context.l10n.relativeTime(s.lastUsedAt!));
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
            label: context.l10n.commonOptions(s.name.toString()),
            menuChildren: [
              if (s.kind != 'o_auth' && s.kind != 'browser_state')
                TRMenuItem(
                  leadingIcon: const Icon(LucideIcons.refreshCw),
                  onPressed: onReplace,
                  child: Text(context.l10n.filesReplace),
                ),
              TRMenuItem(
                leadingIcon: const Icon(LucideIcons.trash2),
                onPressed: onDelete,
                child: Text(context.l10n.commonDelete),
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
    for (final f in widget.secret.fields)
      if (f != 'totp' && f != 'totp_seed') f: TextEditingController(),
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

  String _label(String field) => switch (field) {
    'username' => context.l10n.vaultUsernameOrEmail,
    'password' => context.l10n.authPassword,
    'token' => context.l10n.vaultAPIToken,
    _ => field,
  };

  static bool _masked(String field) => !const {'username', 'email', 'user'}.contains(field);

  Future<void> _submit() async {
    final values = {
      for (final e in _fields.entries)
        if (e.value.text.isNotEmpty) e.key: e.value.text,
    };
    if (values.isEmpty) {
      setState(() => _error = context.l10n.vaultEnterAtLeastOneValue);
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
      title: Text(context.l10n.vaultReplace(widget.secret.name.toString())),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          TRText(
            context.l10n.vaultReplaceHint(_host(widget.secret.origin).toString()),
            variant: TRTextVariant.bodySm,
            color: TRTextColor.muted,
          ),
          for (final (i, f) in _fields.keys.indexed)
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
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.primary,
            loading: _busy,
            onPressed: _busy ? null : _submit,
            child: Text(context.l10n.filesReplace),
          ),
        ],
      ),
    );
  }
}
