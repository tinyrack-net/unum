import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../router.dart';
import '../session.dart';
import '../widgets.dart';
import 'environments_page.dart';
import 'home_shell.dart';
import 'llm_fields.dart';
import 'mcp_page.dart';
import 'policy_page.dart';
import 'provider_dialog.dart';
import 'apps_page.dart';
import 'files_page.dart';
import 'notes_page.dart';
import 'subagents_page.dart';
import 'schedules_page.dart';
import 'skills_page.dart';
import 'this_device_page.dart';
import 'vault_page.dart';

enum _SettingsGroup {
  assistant('Assistant'),
  features('Features'),
  workspace('Workspace'),
  security('Access & security');

  const _SettingsGroup(this.label);
  final String label;
}

enum SettingsCategory {
  model(_SettingsGroup.assistant, LucideIcons.sparkles, 'Language model', 'Choose a provider and model'),
  skills(_SettingsGroup.assistant, LucideIcons.bookOpenText, 'Skills', 'Manage reusable instructions'),
  mcp(_SettingsGroup.assistant, LucideIcons.plug, 'MCP services', 'Connect tools and services'),
  apps(_SettingsGroup.features, LucideIcons.blocks, 'Apps', 'Manage apps created by your assistant'),
  notes(_SettingsGroup.features, LucideIcons.notebook, 'Notes', 'Manage saved notes and assistant access'),
  subagents(
    _SettingsGroup.features,
    LucideIcons.network,
    'Subagents',
    'Delegate tasks to specialized assistants',
  ),
  scheduledTasks(
    _SettingsGroup.features,
    LucideIcons.calendarClock,
    'Scheduled tasks',
    'Manage recurring and one-time tasks',
  ),
  vault(_SettingsGroup.features, LucideIcons.lockKeyhole, 'Vault', 'Manage saved sign-ins and credentials'),
  files(_SettingsGroup.workspace, LucideIcons.folder, 'Files', 'Files shared with the assistant'),
  environments(
    _SettingsGroup.workspace,
    LucideIcons.server,
    'Environments',
    'Sandboxes and connected computers',
  ),
  thisDevice(
    _SettingsGroup.workspace,
    LucideIcons.smartphone,
    'This device',
    'Choose what AGENT can use here',
  ),
  policy(
    _SettingsGroup.security,
    LucideIcons.shieldCheck,
    'Permissions',
    'Choose which actions need approval',
  ),
  devices(
    _SettingsGroup.security,
    LucideIcons.monitorSmartphone,
    'Signed-in devices',
    'Review and end active sessions',
  ),
  account(_SettingsGroup.security, LucideIcons.userRound, 'Account', 'Change password or sign out');

  const SettingsCategory(this._group, this.icon, this.label, this.description);

  final _SettingsGroup _group;
  final IconData icon;
  final String label;
  final String description;

  /// Path segment: `this-device` for [thisDevice].
  String get slug => name.replaceAllMapped(RegExp('[A-Z]'), (m) => '-${m[0]!.toLowerCase()}');

  static SettingsCategory? parse(String? slug) => values.where((c) => c.slug == slug).firstOrNull;
}

/// Settings with its own category navigation, around the router's nested
/// navigator ([child]).
///
/// * Phones: `/settings` is the category list; a category is pushed over it,
///   so Back (browser, system or the header button) returns to the list.
/// * Wider windows: the list stays beside the content. `/settings` shows the
///   first category, `/settings/<category>` the chosen one.
///
/// The router owns every page, so history, deep links and Android Back need
/// no code here.
class SettingsShell extends StatelessWidget {
  const SettingsShell({required this.session, required this.location, required this.child, super.key});

  final AppSession session;
  final String location;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final selected = SettingsCategory.parse(Uri.parse(location).pathSegments.elementAtOrNull(1));
    return TRAdaptiveNavigationLayout(
      navigationPaneWidth: TRMeasurements.measureLg,
      navigationPane: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const TRPaneHeader(leading: HomeShell.menuButton, title: Text('Settings')),
          Expanded(child: SettingsCategoryList(selected: selected ?? SettingsCategory.values.first)),
        ],
      ),
      contentPane: child,
    );
  }
}

class SettingsCategoryList extends StatelessWidget {
  const SettingsCategoryList({this.selected, this.compact = false, super.key});

  final SettingsCategory? selected;

  /// Phone list: rows carry a description and push the category.
  final bool compact;

  @override
  Widget build(BuildContext context) => TRNavigationPane(
    children: [
      for (final group in _SettingsGroup.values)
        TRNavigationSection(
          label: Semantics(header: true, child: Text(group.label)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final c in SettingsCategory.values.where((c) => c._group == group))
                TRNavigationRow(
                  leading: Icon(c.icon),
                  label: Text(c.label),
                  description: compact ? Text(c.description) : null,
                  // A chevron promises a deeper page: true on phones, where the
                  // category is pushed; beside the content it switches in place.
                  disclosure: compact,
                  selected: c == selected,
                  // `go`, not `push`: /settings/<category> is a child route, so the
                  // router stacks it over the list (with the push transition) and the
                  // address bar and browser history follow.
                  onPressed: () => context.go(Routes.settingsCategory(c)),
                ),
            ],
          ),
        ),
    ],
  );
}

/// `/settings`: the category list on phones, the first category elsewhere.
class SettingsIndexPage extends StatelessWidget {
  const SettingsIndexPage({required this.session, super.key});

  final AppSession session;

  @override
  Widget build(BuildContext context) {
    final compact = TRAdaptiveLayoutScope.of(context).widthClass == TRAdaptiveWidthClass.compact;
    if (!compact) return SettingsCategoryPage(session: session, category: SettingsCategory.values.first);
    return const Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TRPaneHeader(leading: HomeShell.menuButton, title: Text('Settings')),
        Expanded(child: SettingsCategoryList(compact: true)),
      ],
    );
  }
}

/// `/settings/skills/<id>`: the skill editor, with Back to the list.
class SkillEditorPage extends StatelessWidget {
  const SkillEditorPage({required this.session, required this.id, super.key});

  final AppSession session;
  final String id;

  @override
  Widget build(BuildContext context) => SkillEditor(
    session: session,
    id: id,
    leading: TRIconButton(
      appearance: TRAppearance.ghost,
      label: context.l10n.settingsBackToSkills,
      icon: const Icon(LucideIcons.arrowLeft),
      onPressed: () => context.go(Routes.skills),
    ),
  );
}

/// `/settings/<category>`.
class SettingsCategoryPage extends StatelessWidget {
  const SettingsCategoryPage({required this.session, required this.category, super.key});

  final AppSession session;
  final SettingsCategory category;

  @override
  Widget build(BuildContext context) {
    final compact = TRAdaptiveLayoutScope.of(context).widthClass == TRAdaptiveWidthClass.compact;
    final leading = compact
        ? TRIconButton(
            appearance: TRAppearance.ghost,
            label: context.l10n.settingsBackToSettings,
            icon: const Icon(LucideIcons.arrowLeft),
            // Back to the parent route, whether the category was opened from
            // the list or by a deep link.
            onPressed: () => context.go(Routes.settings),
          )
        : null;
    return switch (category) {
      SettingsCategory.model => ModelSettings(session: session, leading: leading),
      SettingsCategory.environments => EnvironmentsPage(
        config: session.config!,
        onUnauthorized: session.unauthorized,
        leading: leading,
      ),
      SettingsCategory.apps => AppsSettings(session: session, leading: leading),
      SettingsCategory.files => FilesSettings(session: session, leading: leading),
      SettingsCategory.subagents => SubagentsPage(session: session, leading: leading),
      SettingsCategory.scheduledTasks => SchedulesPage(session: session, leading: leading),
      SettingsCategory.notes => NotesPage(session: session, leading: leading),
      SettingsCategory.skills => SkillsSettings(session: session, leading: leading),
      SettingsCategory.mcp => McpSettings(session: session, leading: leading),
      SettingsCategory.vault => VaultSettings(session: session, leading: leading),
      SettingsCategory.policy => PolicySettings(session: session, leading: leading),
      SettingsCategory.thisDevice => ThisDeviceSettings(session: session, leading: leading),
      SettingsCategory.devices => DeviceSettings(session: session, leading: leading),
      SettingsCategory.account => AccountSettings(session: session, leading: leading),
    };
  }
}

/// Language model provider, key and model.
class ModelSettings extends StatefulWidget {
  const ModelSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<ModelSettings> createState() => _ModelSettingsState();
}

class _ModelSettingsState extends State<ModelSettings> {
  late final CoreApi _api = widget.session.api;
  LlmFieldsController? _llm;
  LlmSettings? _saved;
  LlmProviders? _connections;
  String? _error;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _llm?.dispose();
    super.dispose();
  }

  Future<void> _load() => _guard(widget.session, (e) => setState(() => _error = e), () async {
    final connections = await _api.providers();
    final initial = connections.providers.where((p) => p.legacy).firstOrNull;
    final llm = initial == null ? null : LlmSettings.fromProvider(initial);
    if (!mounted) return;
    setState(() {
      _error = null;
      _connections = connections;
      _saved = llm;
      _llm?.dispose();
      _llm = llm == null
          ? null
          : LlmFieldsController(
              baseUrl: llm.baseUrl,
              model: llm.model,
              serverHasKey: llm.keySource != 'none',
            );
    });
  });

  bool get _hasChanges {
    final llm = _llm;
    final saved = _saved;
    if (llm == null || saved == null) return false;
    return llm.baseUrl.text.trim() != saved.baseUrl ||
        llm.model.text.trim() != saved.model ||
        llm.apiKeyOrNull != null;
  }

  Future<void> _save() async {
    if (_saving || !_hasChanges) return;
    final llm = _llm!;
    setState(() {
      _saving = true;
      _error = null;
    });
    await _guard(widget.session, (e) => setState(() => _error = e), () async {
      final saved = await _api.saveLlmSettings(
        baseUrl: llm.baseUrl.text.trim(),
        apiKey: llm.apiKeyOrNull,
        model: llm.model.text.trim(),
      );
      if (!mounted) return;
      llm.apiKey.clear();
      setState(() => _saved = saved);
      snack(context, context.l10n.settingsModelSaved(saved.model.toString()));
    });
    if (mounted) setState(() => _saving = false);
  }

  Future<void> _change(Future<LlmProviders> Function() run) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final result = await run();
      if (mounted) setState(() => _connections = result);
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        setState(() => _error = e.message);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _edit([LlmProviderView? provider]) async {
    final result = await showTRDialog<LlmProviders>(
      context: context,
      builder: (_) =>
          ProviderDialog(session: widget.session, presets: _connections!.presets, provider: provider),
    );
    if (result != null && mounted) setState(() => _connections = result);
  }

  Future<void> _remove(LlmProviderView p) async {
    final ok = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text('Remove ${p.name}?'),
        description: const Text('This deletes the connection and its saved key and headers from the vault.'),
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
    if (mounted && ok == true) await _change(() => _api.deleteProvider(p.id));
  }

  Widget _providers(LlmProviders c) => Section(
    title: 'Default provider',
    description: 'New messages use the selected connection.',
    child: Column(
      spacing: TRSpacing.medium,
      children: [
        for (final p in c.providers)
          Row(
            spacing: TRSpacing.small,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TRText(p.name, weight: TRTextWeight.medium, truncate: true),
                    TRText(
                      p.legacy ? _saved!.model : p.model,
                      color: TRTextColor.muted,
                      variant: TRTextVariant.bodySm,
                      truncate: true,
                    ),
                  ],
                ),
              ),
              if (p.id == c.defaultId)
                const TRText('Default', color: TRTextColor.muted)
              else
                TRButton(
                  appearance: TRAppearance.outline,
                  onPressed: _saving ? null : () => _change(() => _api.selectProvider(p.id)),
                  child: const Text('Use'),
                ),
              if (!p.legacy && !_saving)
                TRMenu.icon(
                  label: 'Options for ${p.name}',
                  icon: const Icon(LucideIcons.ellipsis),
                  menuChildren: [
                    TRMenuItem(
                      leadingIcon: const Icon(LucideIcons.pencil),
                      onPressed: () => _edit(p),
                      child: const Text('Edit provider'),
                    ),
                    if (p.id != c.defaultId)
                      TRMenuItem(
                        leadingIcon: const Icon(LucideIcons.trash2),
                        onPressed: () => _remove(p),
                        child: const Text('Remove'),
                      ),
                  ],
                ),
            ],
          ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final llm = _llm;
    final connections = _connections;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: const Text('Language model'),
        actions: [
          TRButton(
            intent: TRIntent.primary,
            leading: const Icon(LucideIcons.plus),
            onPressed: connections == null || _saving ? null : () => _edit(),
            child: const Text('Add provider'),
          ),
        ],
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        if (_error != null) ErrorAlert(_error!),
        if (connections != null) _providers(connections),
        if (connections == null && _error != null) TRButton(onPressed: _load, child: const Text('Retry')),
        if (connections == null && _error == null) const Center(child: TRSpinner()),
        if (connections != null &&
            connections.providers.any((p) => p.legacy && p.id == connections.defaultId))
          Section(
            title: 'Initial connection',
            description: switch (_saved?.keySource) {
              'custom' => 'Uses your saved API key. Leave the key blank to keep it.',
              'server' => 'Uses the server’s API key. Enter a key to override it.',
              null => null,
              _ => 'Enter the provider URL and an API key if required.',
            },
            footer: [
              ListenableBuilder(
                listenable: Listenable.merge([llm?.baseUrl, llm?.apiKey, llm?.model]),
                builder: (context, _) => TRButton(
                  intent: TRIntent.primary,
                  loading: _saving,
                  onPressed: _saving || !_hasChanges ? null : _save,
                  child: const Text('Save changes'),
                ),
              ),
            ],
            child: llm == null
                ? const Center(child: TRSpinner())
                : LlmFields(controller: llm, api: _api, enabled: !_saving),
          ),
      ],
    );
  }
}

/// Signed-in apps and browsers.
class DeviceSettings extends StatefulWidget {
  const DeviceSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<DeviceSettings> createState() => _DeviceSettingsState();
}

class _DeviceSettingsState extends State<DeviceSettings> {
  late final CoreApi _api = widget.session.api;
  List<SessionInfo>? _sessions;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() => _guard(widget.session, (e) => setState(() => _error = e), () async {
    final sessions = await _api.sessions();
    if (mounted) setState(() => _sessions = sessions);
  });

  Future<void> _revoke(SessionInfo s) => _guard(widget.session, (e) => setState(() => _error = e), () async {
    await _api.revokeSession(s.id);
    if (s.current) {
      await widget.session.signOut();
      return;
    }
    await _load();
    if (mounted) snack(context, context.l10n.settingsSignedOutDevice(s.name.toString()));
  });

  @override
  Widget build(BuildContext context) {
    final sessions = _sessions;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(context.l10n.settingsDevices),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        if (_error != null) ErrorAlert(_error!),
        Section(
          title: context.l10n.settingsActiveSessions,
          description: context.l10n.settingsSignOutAnyAppOrBrowserYou,
          child: sessions == null
              ? const Center(child: TRSpinner())
              : Column(
                  children: [
                    for (final (i, s) in sessions.indexed) ...[
                      if (i > 0) const TRSeparator(),
                      _DeviceRow(session: s, onRevoke: () => _revoke(s)),
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

/// Password and sign out.
class AccountSettings extends StatelessWidget {
  const AccountSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  Future<void> _changePassword(BuildContext context) async {
    final changed = await showTRDialog<bool>(
      context: context,
      builder: (_) => _PasswordDialog(api: session.api),
    );
    if (changed == true && context.mounted) snack(context, context.l10n.settingsPasswordChanged);
  }

  @override
  Widget build(BuildContext context) {
    return PageBody(
      header: TRPaneHeader(
        leading: leading,
        title: Text(context.l10n.settingsAccount),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        Section(
          title: context.l10n.authPassword,
          description: context.l10n.settingsOnePasswordProtectsThisServerEveryApp,
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: TRButton(
              appearance: TRAppearance.outline,
              onPressed: () => _changePassword(context),
              leading: const Icon(LucideIcons.keyRound),
              child: Text(context.l10n.settingsChangePassword),
            ),
          ),
        Section(
          title: context.l10n.settingsCurrentSession,
          description: context.l10n.settingsSigningOutHereKeepsYourOtherDevices,
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: TRButton(
              appearance: TRAppearance.outline,
              intent: TRIntent.danger,
              onPressed: session.signOut,
              leading: const Icon(LucideIcons.logOut),
              child: Text(context.l10n.settingsSignOut),
            ),
          ),
        ),
      ],
    );
  }
}

Future<void> _guard(AppSession session, void Function(String) onError, Future<void> Function() f) async {
  try {
    await f();
  } on ApiException catch (e) {
    if (e.unauthorized) {
      await session.unauthorized();
      return;
    }
    onError(e.message);
  }
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({required this.session, required this.onRevoke});

  final SessionInfo session;
  final VoidCallback onRevoke;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    final s = session;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: TRSpacing.medium),
      child: Row(
        spacing: TRSpacing.medium,
        children: [
          Icon(_icon(s.name), size: 18, color: colors.textMuted),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: TRSpacing.extraSmall,
              children: [
                Row(
                  spacing: TRSpacing.small,
                  children: [
                    Flexible(child: TRText(s.name, truncate: true)),
                    if (s.current)
                      TRBadge(variant: TRStatusVariant.info, child: Text(context.l10n.settingsThisDevice)),
                  ],
                ),
                TRText(
                  context.l10n.settingsSessionActivity(
                    context.l10n.relativeTime(s.lastSeen),
                    context.l10n.relativeTime(s.createdAt),
                  ),
                  variant: TRTextVariant.bodySm,
                  color: TRTextColor.muted,
                ),
              ],
            ),
          ),
          TRButton(
            appearance: TRAppearance.ghost,
            intent: TRIntent.danger,
            onPressed: onRevoke,
            child: Text(s.current ? context.l10n.settingsSignOut : context.l10n.settingsRevoke),
          ),
        ],
      ),
    );
  }

  static IconData _icon(String name) {
    final n = name.toLowerCase();
    if (n.contains('browser') || n.contains('web')) return LucideIcons.globe;
    if (n.contains('android') || n.contains('iphone') || n.contains('phone')) return LucideIcons.smartphone;
    return LucideIcons.monitor;
  }
}

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({required this.api});

  final CoreApi api;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _current = TextEditingController();
  final _next = TextEditingController();
  String? _error;
  bool _busy = false;

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.changePassword(_current.text, _next.text);
      if (mounted) Navigator.pop(context, true);
    } on ApiException catch (e) {
      setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return TRDialog(
      title: Text(context.l10n.settingsChangePassword),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          TRTextField(
            label: context.l10n.settingsCurrentPassword,
            controller: _current,
            obscureText: true,
            autofocus: true,
          ),
          TRTextField(
            label: context.l10n.settingsNewPassword,
            helperText: context.l10n.setupLength,
            controller: _next,
            obscureText: true,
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
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.primary,
            loading: _busy,
            onPressed: _busy ? null : _submit,
            child: Text(context.l10n.settingsChange),
          ),
        ],
      ),
    );
  }
}
