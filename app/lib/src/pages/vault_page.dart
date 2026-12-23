import '../command_lane.dart';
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
import '../text_roles.dart';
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

class _VaultSettingsState extends State<VaultSettings> with CommandLane, SettingsAsyncAction, LiveResources {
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

  Future<void> _load() => runRead(_read);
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
      description: context.l10n.vaultDeleteConsequences(_host(s.origin).toString()),
    );
    if (ok != true) return;
    await runThenRead(
      () async {
        await _api.deleteSecret(s.id);
        if (!mounted) return;
        _secrets = _secrets?.where((item) => item.id != s.id).toList();
      },
      () async {
        await _read();
        if (mounted) {
          TRToast.show(
            context,
            message: context.l10n.vaultDeleted(s.name.toString()),
            variant: TRStatusVariant.success,
          );
        }
      },
    );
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
      retry: retryRead,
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
            disclosure: false,
            alignToControl: true,
            leading: Icon(LucideIcons.keyRound),
            description: true,
            wrapMetadata: true,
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
    _ => s.kind,
  };
  final used = s.lastUsedAt == null
      ? context.l10n.vaultNeverUsed
      : context.l10n.vaultUsedAt(context.l10n.relativeTime(s.lastUsedAt!));
  return TRNavigationRow.staticContent(
    label: Text(s.name),
    description: Text('$kind · ${_host(s.origin)} · $used'),
    leading: Icon(switch (s.kind) {
      'login' => LucideIcons.keyRound,
      'o_auth' => LucideIcons.link,
      _ => LucideIcons.keySquare,
    }),
    trailing: TRMenu.icon(
      icon: const Icon(LucideIcons.ellipsis),
      label: context.l10n.commonOptions(s.name.toString()),
      menuChildren: [
        if (s.kind != 'o_auth')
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

class _ReplaceDialogState extends State<_ReplaceDialog> with CommandLane, EditorSubmission {
  late final Map<String, TextEditingController> _fields = {
    for (final f in widget.secret.fields)
      if (f != 'totp' && f != 'totp_seed') f: TextEditingController(),
  };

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

  @override
  String? validateSubmission() =>
      _fields.values.every((c) => c.text.isEmpty) ? context.l10n.vaultEnterAtLeastOneValue : null;

  @override
  Future<void> writeSubmission() => widget.api.replaceSecret(widget.secret, {
    for (final e in _fields.entries)
      if (e.value.text.isNotEmpty) e.key: e.value.text,
  });

  @override
  void afterSubmission() {
    for (final field in _fields.values) {
      field.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppEditor(
      title: Text(context.l10n.vaultReplace(widget.secret.name.toString())),
      content: TRFlowColumn.fields(
        children: [
          AppText.support(context.l10n.vaultReplaceHint(_host(widget.secret.origin).toString())),
          TRSettingsForm(
            children: [
              for (final (i, f) in _fields.keys.indexed)
                TRTextField(
                  label: _label(f),
                  controller: _fields[f],
                  textInputAction: i == _fields.length - 1 ? TextInputAction.done : TextInputAction.next,
                  obscureText: _masked(f),
                  onSubmitted: i == _fields.length - 1 ? (_) => submit() : null,
                  maxLines: 1,
                  autofocus: i == 0,
                ),
            ],
          ),
          if (submissionError case final message?) ErrorAlert(message),
        ],
      ),

      busy: submitting,
      fields: {for (final c in _fields.values) c: ''},
      primaryAction: submitAction(context.l10n.filesReplace),
    );
  }
}
