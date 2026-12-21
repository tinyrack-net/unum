import '../live_resources.dart';
import '../queries.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'package:unum_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../editor.dart';
import '../session.dart';
import '../demo/demo_session.dart';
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

class _VaultSettingsState extends State<VaultSettings> with SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  late final CoreApi _api = widget.session.api;
  List<SecretInfo>? _secrets;

  @override
  void initState() {
    super.initState();
    _secrets = widget.session.queries.peek(Queries.secrets);

    watchResources(widget.session, {'vault'}, () async {
      if (busy || ModalRoute.isCurrentOf(context) == false) throw const RetryResource();
      await _load();
      if (error != null) throw const RetryResource();
    });
    _load();
  }

  Future<void> _load() => run(_read);
  Future<void> _read() async {
    final s = await widget.session.queries.fetch(Queries.secrets);
    if (!mounted) return;
    _secrets = s;
    if (s.isNotEmpty) widget.session.onScenario(context, 'vault.delete', () => _delete(s.first));
  }

  Future<void> _delete(SecretInfo s) async {
    final ok = await confirmSettingsDanger(
      context,
      title: context.l10n.commonDeletePrompt(s.name.toString()),
      action: context.l10n.commonDelete,
      description: s.kind == 'browser_state'
          ? context.l10n.vaultBrowserDelete
          : context.l10n.vaultDeleteConsequences(_host(s.origin).toString()),
    );
    if (ok != true) return;
    await run(() async {
      await _api.deleteSecret(s.id);
      if (!mounted) return;
      _secrets = _secrets?.where((item) => item.id != s.id).toList();
      await _read();
      if (mounted) {
        TRToast.show(
          context,
          message: context.l10n.vaultDeleted(s.name.toString()),
          variant: TRStatusVariant.success,
        );
      }
    });
  }

  Future<void> _replace(SecretInfo s) async {
    final changed = await showTREditor<bool>(
      context: context,
      builder: (_) => _ReplaceDialog(api: _api, secret: s),
    );
    if (changed == true) {
      await _load();
      if (mounted) {
        TRToast.show(
          context,
          message: context.l10n.vaultUpdated(s.name.toString()),
          variant: TRStatusVariant.success,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final secrets = _secrets;
    return SettingsPage(
      pattern: const Collection(),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.vault),
      error: error,
      retry: _load,
      children: [
        ...settingsCollection(
          items: secrets,
          error: error,
          section: (child) => TRNavigationSection(
            label: Semantics(header: true, child: Text(context.l10n.vaultStoredCredentials)),
            child: child,
          ),
          skeleton: const LoadingRows(
            settings: true,
            leading: Icon(LucideIcons.keyRound),
            description: true,
            trailing: loadingMenu,
          ),
          empty: SettingsEmptyState(
            context.l10n.vaultNothingStoredYet,
            leading: const Icon(LucideIcons.keyRound),
            description: context.l10n.vaultSetupHint,
          ),
          content: (secrets) => [
            TRSettingsGroup(
              children: [
                for (final s in secrets)
                  _secretRow(
                    context,
                    s,
                    onReplace: busy ? null : () => _replace(s),
                    onDelete: busy ? null : () => _delete(s),
                  ),
              ],
            ),
          ],
        ),
      ],
    );
  }
}

String _host(String origin) => Uri.tryParse(origin)?.host ?? origin;

TRNavigationRow _secretRow(
  BuildContext context,
  SecretInfo s, {
  required VoidCallback? onReplace,
  required VoidCallback? onDelete,
}) {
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
  return TRNavigationRow.staticContent(
    label: Text(s.name),
    description: Text('$kind · ${_host(s.origin)} · $used'),
    leading: Icon(switch (s.kind) {
      'login' => LucideIcons.keyRound,
      'o_auth' => LucideIcons.link,
      'browser_state' => LucideIcons.cookie,
      _ => LucideIcons.keySquare,
    }),
    trailing: TRMenu.icon(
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
  );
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
    if (_busy) return;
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
      if (mounted) {
        for (final c in _fields.values) {
          c.clear();
        }
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppEditor(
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
          TRSettingsForm(
            children: [
              for (final (i, f) in _fields.keys.indexed)
                TRTextField(
                  label: _label(f),
                  controller: _fields[f],
                  textInputAction: i == _fields.length - 1 ? TextInputAction.done : TextInputAction.next,
                  obscureText: _masked(f),
                  maxLines: 1,
                  autofocus: i == 0,
                ),
            ],
          ),
          if (_error != null) ErrorAlert(_error!),
        ],
      ),

      busy: _busy,
      fields: {for (final c in _fields.values) c: ''},
      primaryAction: TRButton(
        intent: TRIntent.primary,
        loading: _busy,
        onPressed: _busy ? null : _submit,
        child: Text(context.l10n.filesReplace),
      ),
    );
  }
}
