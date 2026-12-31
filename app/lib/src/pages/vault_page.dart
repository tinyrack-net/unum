import 'package:go_router/go_router.dart';

import '../router.dart';
import '../command_lane.dart';
import '../live_resources.dart';
import '../queries.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory, SettingsUp;

import 'package:unum_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import 'vault_editor.dart';

import 'package:intl/intl.dart';

import '../session.dart';
import '../demo/demo_session.dart';
import '../loading.dart';
import '../text_roles.dart';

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
    final multi = s.where((entry) => entry.origins.length > 1).firstOrNull;
    if (multi != null) widget.session.onScenario(context, 'vault.edit', () => _edit(existing: multi));
    if (s.isNotEmpty) widget.session.onScenario(context, 'vault.delete', () => _delete(s.first));
  }

  Future<void> _delete(SecretInfo s) => run(() async {
    if (await removeVaultSecret(context, widget.session, s) && mounted) {
      _secrets = _secrets?.where((item) => item.id != s.id).toList();
      await _read();
    }
  });

  Future<void> _edit({SecretInfo? existing}) async {
    final router = GoRouter.maybeOf(context);
    if (router != null) {
      _creating = existing == null;
      router.go(Routes.detail(SettingsCategory.vault, existing?.id ?? 'new'));
      return;
    }
    final saved = await showVaultEditor(context, widget.session, existing: existing);
    if (mounted && (saved != null || existing != null)) await _refresh(existing == null);
  }

  Future<void> _refresh(bool created) async {
    if (created) {
      _kind = 'all';
      _search.clear();
      _searching = false;
    }
    await _load();
  }

  bool _visible = true;
  bool _creating = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = ModalRoute.isCurrentOf(context) != false;
    if (visible && !_visible && widget.session.queries.peek(Queries.secrets) == null) {
      _refresh(_creating);
    }
    _visible = visible;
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
              (s.name.toLowerCase().contains(query) ||
                  [...s.origins, ...s.fields, s.kind].any((value) => value.toLowerCase().contains(query))),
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
          items: items == null ? null : vaultChoices(items),
          error: error,
          section: (child) => TRSettingsSection(
            title: _kind == 'all' ? l.vaultStoredCredentials : _kindLabel(l, _kind),
            child: child,
          ),
          skeleton: const LoadingRows(settings: true, leading: Icon(LucideIcons.keyRound), description: true),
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
    final target = [
      for (final origin in s.origins) origin.startsWith('https://') ? origin.substring(8) : origin,
      _kindLabel(l, s.kind),
    ].join(' · ');
    return TRNavigationRow(
      onPressed: busy ? null : () => _edit(existing: s),
      label: Text(s.name),
      description: Text(target),
      leading: Icon(switch (s.kind) {
        'login' => LucideIcons.keyRound,
        'o_auth' => LucideIcons.link,
        _ => LucideIcons.keySquare,
      }),
    );
  }
}

/// Resolve bookmarks by ID only. A missing credential must never open a creation form.
class VaultDetailPage extends StatefulWidget {
  const VaultDetailPage({required this.session, required this.id, super.key});
  final AppSession session;
  final String id;
  @override
  State<VaultDetailPage> createState() => _VaultDetailPageState();
}

class _VaultDetailPageState extends State<VaultDetailPage> with CommandLane, SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  SecretInfo? _existing;
  bool get _creating => widget.id == 'new';
  @override
  void initState() {
    super.initState();
    if (_creating) return;
    final queries = widget.session.queries;
    _existing = queries.peek(Queries.secrets)?.where((s) => s.id == widget.id).firstOrNull;
    if (_existing == null) {
      runRead(() async {
        final items = await queries.fetch(Queries.secrets);
        _existing = items.where((s) => s.id == widget.id).firstOrNull;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    if (!_creating && _existing == null) {
      return SettingsPage(
        leading: const SettingsUp(),
        heading: SettingsHeading.secondary(l.vaultEditorEdit, readingColumn: true),
        pattern: const Detail(),
        error: error ?? (busy ? null : l.vaultMissing),
        retry: retryRead,
        children: [if (busy) const LoadingRows(settings: true, disclosure: false, description: true)],
      );
    }
    return VaultEditorPage(
      session: widget.session,
      existing: _existing,
      leading: const SettingsUp(),
      onSaved: (_) => context.go(Routes.settingsCategory(SettingsCategory.vault)),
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

Future<bool> removeVaultSecret(BuildContext context, AppSession session, SecretInfo secret) async {
  final usage = await session.api.secretUsage(secret.id);
  if (!context.mounted) return false;
  final l = context.l10n;
  final approved = await confirmSettingsDanger(
    context,
    title: l.commonDeletePrompt(secret.name),
    action: l.commonDelete,
    description: [
      l.vaultDeleteConsequences(secret.targets),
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
}) => showVaultEditor(context, session, existing: secret, allowDelete: allowDelete);

class VaultUsageSection extends StatefulWidget {
  const VaultUsageSection({
    required this.session,
    required this.secret,
    required this.allowDelete,
    required this.onDelete,
    required this.busy,
    required this.dirty,
    super.key,
  });
  final bool busy;
  final bool dirty;
  final VoidCallback? onDelete;
  final AppSession session;
  final SecretInfo secret;
  final bool allowDelete;
  @override
  State<VaultUsageSection> createState() => _VaultUsageSectionState();
}

class _VaultUsageSectionState extends State<VaultUsageSection> with CommandLane, SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  List<SecretUsage>? _usage;
  List<McpServerInfo> _servers = const [];

  // Usage includes display names, not service IDs. Never guess among duplicates.
  McpServerInfo? _service(SecretUsage usage) {
    if (usage.kind != 'mcp') return null;
    final matches = _servers.where((s) => (s.title.isEmpty ? s.name : s.title) == usage.name);
    return matches.length == 1 ? matches.first : null;
  }

  Future<void> _resolveServices() async {
    try {
      final servers = await widget.session.queries.fetch(Queries.mcpServers);
      if (mounted) setState(() => _servers = servers);
    } on Exception {
      // The usage list and deletion must remain available if MCP is offline.
    }
  }

  @override
  void initState() {
    super.initState();
    runRead(() async {
      _usage = await widget.session.api.secretUsage(widget.secret.id);
      if (mounted &&
          widget.allowDelete &&
          _usage!.any((u) => u.kind == 'mcp') &&
          GoRouter.maybeOf(context) != null) {
        _resolveServices();
      }
    });
  }

  String? _destination(SecretUsage usage) {
    if (!widget.allowDelete || GoRouter.maybeOf(context) == null) return null;
    return switch (usage.kind) {
      'capsule' => Routes.capsuleManage(usage.name),
      'provider' => Routes.settingsCategory(SettingsCategory.model),
      'mcp' => switch (_service(usage)) {
        final service? => Routes.detail(SettingsCategory.mcp, service.id),
        null => Routes.settingsCategory(SettingsCategory.mcp),
      },
      _ => null,
    };
  }

  TRNavigationRow _link(SecretUsage usage) {
    final target = _destination(usage);
    final l = context.l10n;
    final label = Text(_usageLabel(l, usage));
    final description = switch (_service(usage)?.connection) {
      'connected' => Text(l.requestConnected),
      'needs_auth' => Text(l.mcpSignInNeeded),
      'error' => Text(l.environmentsDisconnected),
      _ => null,
    };
    return target == null
        ? TRNavigationRow.staticContent(label: label)
        : TRNavigationRow(label: label, description: description, onPressed: () => context.go(target));
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final s = widget.secret;
    final date = DateFormat.yMMMd(l.localeName).add_jm();
    TRNavigationRow field(String label, String value) =>
        TRNavigationRow.staticContent(label: Text(label), description: AppText.selectableDetail(value));
    return TRFlowColumn.fields(
      children: [
        TRSettingsSection(
          title: l.vaultUsedBy,
          child: TRSettingsGroup(
            children: [
              if (_usage == null)
                TRNavigationRow.staticContent(
                  label: error == null ? const LoadingLine(.4) : Text(l.vaultUsageError),
                  trailing: retryRead == null
                      ? null
                      : TRButton(onPressed: retryRead, child: Text(l.commonTryAgain)),
                )
              else if (_usage!.isEmpty)
                TRNavigationRow.staticContent(label: Text(l.vaultNoLinks))
              else
                for (final usage in _usage!) _link(usage),
            ],
          ),
        ),
        TRSettingsSection(
          title: l.vaultActivity,
          child: TRSettingsGroup(
            children: [
              field(l.vaultLastUsedOn, s.lastUsedAt == null ? l.vaultNeverUsed : date.format(s.lastUsedAt!)),
              field(l.vaultCreatedOn, date.format(s.createdAt)),
              field(l.vaultUpdatedOn, date.format(s.updatedAt)),
            ],
          ),
        ),
        if (widget.allowDelete)
          TRSettingsGroup(
            children: [
              settingsDangerRow(
                label: l.commonDelete,
                busy: widget.busy,
                dirty: widget.dirty,
                onPressed: _usage == null ? null : widget.onDelete,
                description: l.vaultDeleteConsequences(widget.secret.targets),
              ),
            ],
          ),
      ],
    );
  }
}
