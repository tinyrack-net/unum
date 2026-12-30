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
import '../action_roles.dart';
import 'vault_editor.dart';

import 'package:intl/intl.dart';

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
  final _search = TextEditingController();
  bool _searching = false;
  String _kind = 'all';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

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

  Future<void> _delete(SecretInfo s) => run(() async {
    if (await _remove(context, widget.session, s) && mounted) {
      _secrets = _secrets?.where((item) => item.id != s.id).toList();
      await _read();
    }
  });

  Future<void> _edit({SecretInfo? existing}) async {
    final saved = await showVaultEditor(context, widget.session, existing: existing);
    if (!mounted || saved == null) return;
    if (existing == null) {
      _kind = 'all';
      _search.clear();
      _searching = false;
    }
    await _load();
  }

  Future<void> _details(SecretInfo s) async {
    await showVaultDetails(context, widget.session, s);
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final create = CollectionCreate(l.vaultAddCredential, busy ? null : () => _edit());
    final query = _search.text.trim().toLowerCase();
    final items = _secrets
        ?.where(
          (s) =>
              (_kind == 'all' || s.kind == _kind) &&
              (s.name.toLowerCase().contains(query) || s.origin.toLowerCase().contains(query)),
        )
        .toList();
    return SettingsPage(
      pattern: Collection(create: create),
      tools: BrowseTools(
        controller: _search,
        placeholder: l.vaultSearchCredentials,
        searching: _searching,
        changed: (_) => setState(() {}),
        toggle: () => setState(() => _searching = !_searching),
        filter: BrowseTools.choices(
          label: l.vaultKind,
          items: {
            'all': l.statusAll,
            for (final kind in ['login', 'api_token', 'o_auth']) kind: _kindLabel(l, kind),
          },
          value: _kind,
          change: (value) {
            if (value != null) setState(() => _kind = value);
          },
        ),
      ),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.vault),
      error: error,
      retry: retryRead,
      children: [
        ...settingsCollection(
          items: items,
          error: error,
          section: (child) => TRSettingsSection(
            title: _kind == 'all' ? l.vaultStoredCredentials : _kindLabel(l, _kind),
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
          empty: _secrets?.isEmpty == true
              ? create.empty(description: l.vaultNothingStoredYet, leading: const Icon(LucideIcons.plus))
              : SettingsEmptyState(l.vaultNoMatches),
          content: (secrets) => [
            TRSettingsGroup(children: [for (final s in secrets) _secretRow(l, s)]),
          ],
        ),
      ],
    );
  }

  TRNavigationRow _secretRow(AppLocalizations l, SecretInfo s) {
    final used = s.lastUsedAt == null ? l.vaultNeverUsed : l.vaultUsedAt(l.relativeTime(s.lastUsedAt!));
    return TRNavigationRow(
      onPressed: busy ? null : () => _details(s),
      disclosure: false,
      alignToControl: true,
      label: Text(s.name),
      description: Text('${_kindLabel(l, s.kind)} · ${s.origin} · $used'),
      leading: Icon(switch (s.kind) {
        'login' => LucideIcons.keyRound,
        'o_auth' => LucideIcons.link,
        _ => LucideIcons.keySquare,
      }),
      trailing: TRMenu.icon(
        icon: const Icon(LucideIcons.ellipsis),
        label: l.commonOptions(s.name),
        menuChildren: [
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.pencil),
            onPressed: busy ? null : () => _edit(existing: s),
            child: Text(l.commonEdit),
          ),
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.trash2),
            onPressed: busy ? null : () => _delete(s),
            child: Text(l.commonDelete),
          ),
        ],
      ),
    );
  }
}

String _kindLabel(AppLocalizations l, String kind) => switch (kind) {
  'login' => l.mcpSignIn,
  'api_token' => l.vaultAPIToken,
  'o_auth' => l.vaultConnectedAccount,
  _ => kind,
};

String _usageLabel(AppLocalizations l, SecretUsage usage) {
  final kind = switch (usage.kind) {
    'capsule' => l.commonCapsule,
    'provider' => l.modelProvider,
    'mcp' => 'MCP',
    _ => usage.kind,
  };
  return '$kind · ${usage.name}';
}

Future<bool> _remove(BuildContext context, AppSession session, SecretInfo secret) async {
  final usage = await session.api.secretUsage(secret.id);
  if (!context.mounted) return false;
  final l = context.l10n;
  final approved = await confirmSettingsDanger(
    context,
    title: l.commonDeletePrompt(secret.name),
    action: l.commonDelete,
    description: [
      l.vaultDeleteConsequences(secret.origin),
      if (usage.isNotEmpty) ...['', l.vaultImpact, for (final entry in usage) _usageLabel(l, entry)],
    ].join('\n'),
  );
  if (!approved || !context.mounted) return false;
  await session.api.removeSecret(secret);
  session.queries.invalidate([Queries.secrets]);
  if (context.mounted) {
    TRToast.show(context, message: l.vaultDeleted(secret.name), variant: TRStatusVariant.success);
  }
  return true;
}

/// Returns the saved metadata after editing, null on dismissal or deletion.
Future<SecretInfo?> showVaultDetails(
  BuildContext context,
  AppSession session,
  SecretInfo secret, {
  bool allowDelete = true,
}) => showTRDialog<SecretInfo>(context: context, builder: (_) => _VaultDetails(session, secret, allowDelete));

class _VaultDetails extends StatefulWidget {
  const _VaultDetails(this.session, this.secret, this.allowDelete);
  final AppSession session;
  final SecretInfo secret;
  final bool allowDelete;
  @override
  State<_VaultDetails> createState() => _VaultDetailsState();
}

class _VaultDetailsState extends State<_VaultDetails> with CommandLane, SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  List<SecretUsage>? _usage;
  @override
  void initState() {
    super.initState();
    runRead(() async {
      _usage = await widget.session.api.secretUsage(widget.secret.id);
    });
  }

  Future<void> _edit() async {
    final saved = await showVaultEditor(context, widget.session, existing: widget.secret);
    if (mounted && saved != null) Navigator.pop(context, saved);
  }

  Future<void> _delete() => run(() async {
    if (await _remove(context, widget.session, widget.secret) && mounted) Navigator.pop(context);
  });

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final s = widget.secret;
    final date = DateFormat.yMMMd(l.localeName).add_jm();
    TRNavigationRow field(String label, String value) =>
        TRNavigationRow.staticContent(label: Text(label), description: AppText.selectableDetail(value));
    return TRDialog(
      title: Text(s.name),
      content: TRFlowColumn.fields(
        children: [
          TRSettingsGroup(
            children: [
              field(l.vaultKind, _kindLabel(l, s.kind)),
              field(l.vaultOrigin, s.origin),
              if (s.fields.isNotEmpty) field(l.vaultFieldNames, s.fields.join(', ')),
              field(l.vaultCreatedOn, date.format(s.createdAt)),
              field(l.vaultUpdatedOn, date.format(s.updatedAt)),
              field(l.vaultLastUsedOn, s.lastUsedAt == null ? l.vaultNeverUsed : date.format(s.lastUsedAt!)),
              field(l.vaultUsedBy, switch (_usage) {
                null => error == null ? '…' : l.vaultUsageError,
                [] => l.vaultNoLinks,
                final entries => entries.map((entry) => _usageLabel(l, entry)).join('\n'),
              }),
            ],
          ),
          if (error case final message?) ErrorAlert(message),
        ],
      ),
      actions: TRActionGroup(
        alignment: WrapAlignment.end,
        children: [
          if (widget.allowDelete)
            TRButton(
              intent: AppAction.destructive,
              appearance: AppAction.editorRemoval,
              onPressed: busy || _usage == null ? null : _delete,
              child: Text(l.commonDelete),
            ),
          TRButton(
            appearance: AppAction.cancel,
            onPressed: () => Navigator.pop(context),
            child: Text(l.windowClose),
          ),
          if (retryRead case final retry?) TRButton(onPressed: retry, child: Text(l.commonTryAgain)),
          TRButton(onPressed: busy ? null : _edit, child: Text(l.commonEdit)),
        ],
      ),
    );
  }
}
