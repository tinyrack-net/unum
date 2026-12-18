import 'package:unum_app/src/l10n/localization.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../router.dart';
import '../session.dart';
import '../loading.dart';
import '../widgets.dart';
import 'environments_page.dart';
import 'home_shell.dart';
import 'instructions_page.dart';
import 'developer_page.dart';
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
  assistant,
  features,
  workspace,
  security;

  String label(AppLocalizations l) => switch (this) {
    _SettingsGroup.assistant => l.settingsAssistant,
    _SettingsGroup.features => l.settingsFeatures,
    _SettingsGroup.workspace => l.settingsWorkspace,
    _SettingsGroup.security => l.settingsSecurity,
  };
}

enum SettingsCategory {
  model(_SettingsGroup.assistant, LucideIcons.sparkles),
  instructions(_SettingsGroup.assistant, LucideIcons.notebook),
  skills(_SettingsGroup.assistant, LucideIcons.bookOpenText),
  mcp(_SettingsGroup.assistant, LucideIcons.plug),
  apps(_SettingsGroup.features, LucideIcons.blocks),
  notes(_SettingsGroup.features, LucideIcons.notebook),
  subagents(_SettingsGroup.features, LucideIcons.network),
  scheduledTasks(_SettingsGroup.features, LucideIcons.calendarClock),
  vault(_SettingsGroup.features, LucideIcons.lockKeyhole),
  files(_SettingsGroup.workspace, LucideIcons.folder),
  environments(_SettingsGroup.workspace, LucideIcons.server),
  thisDevice(_SettingsGroup.workspace, LucideIcons.smartphone),
  policy(_SettingsGroup.security, LucideIcons.shieldCheck),
  devices(_SettingsGroup.security, LucideIcons.monitorSmartphone),
  account(_SettingsGroup.security, LucideIcons.userRound),
  developer(_SettingsGroup.security, LucideIcons.code);

  const SettingsCategory(this._group, this.icon);
  final _SettingsGroup _group;
  final IconData icon;
  String label(AppLocalizations l) => switch (this) {
    SettingsCategory.instructions => l.customInstructions,
    SettingsCategory.developer => l.developerOptions,
    SettingsCategory.model => l.settingsModel,
    SettingsCategory.skills => l.settingsSkills,
    SettingsCategory.mcp => l.settingsMcp,
    SettingsCategory.apps => l.settingsApps,
    SettingsCategory.notes => l.notesTitle,
    SettingsCategory.subagents => l.settingsSubagents,
    SettingsCategory.scheduledTasks => l.schedulesTitle,
    SettingsCategory.vault => l.settingsVault,
    SettingsCategory.files => l.settingsFiles,
    SettingsCategory.environments => l.settingsEnvironments,
    SettingsCategory.thisDevice => l.settingsThisDevice,
    SettingsCategory.policy => l.settingsPolicy,
    SettingsCategory.devices => l.settingsDevices,
    SettingsCategory.account => l.settingsAccount,
  };
  String description(AppLocalizations l) => switch (this) {
    SettingsCategory.instructions => l.instructionsHint,
    SettingsCategory.developer => l.promptInspector,
    SettingsCategory.model => l.settingsModelHint,
    SettingsCategory.skills => l.settingsSkillsHint,
    SettingsCategory.mcp => l.settingsMcpHint,
    SettingsCategory.apps => l.settingsAppsHint,
    SettingsCategory.notes => l.settingsNotesHint,
    SettingsCategory.subagents => l.settingsSubagentsHint,
    SettingsCategory.scheduledTasks => l.settingsSchedulesHint,
    SettingsCategory.vault => l.settingsVaultHint,
    SettingsCategory.files => l.settingsFilesHint,
    SettingsCategory.environments => l.settingsEnvironmentsHint,
    SettingsCategory.thisDevice => l.settingsThisDeviceHint,
    SettingsCategory.policy => l.settingsPolicyHint,
    SettingsCategory.devices => l.settingsDevicesHint,
    SettingsCategory.account => l.settingsAccountHint,
  };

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
          TRPaneHeader(leading: const _SettingsBack(), title: Text(context.l10n.settingsTitle)),
          Expanded(
            child: SettingsCategoryList(
              session: session,
              selected: selected ?? SettingsCategory.values.first,
            ),
          ),
        ],
      ),
      contentPane: TRUiDensityScope(controlSize: TRUiSize.md, child: child),
    );
  }
}

class SettingsCategoryList extends StatelessWidget {
  final AppSession session;
  const SettingsCategoryList({required this.session, this.selected, this.compact = false, super.key});

  final SettingsCategory? selected;

  /// Phone list: rows carry a description and push the category.
  final bool compact;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (context, _) => TRNavigationPane(
      children: [
        for (final group in _SettingsGroup.values)
          TRNavigationSection(
            label: Semantics(header: true, child: Text(group.label(context.l10n))),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final c in SettingsCategory.values.where(
                  (c) => c._group == group && (c != SettingsCategory.developer || session.developer),
                ))
                  TRNavigationRow(
                    leading: Icon(c.icon),
                    label: Text(c.label(context.l10n)),
                    description: compact ? Text(c.description(context.l10n)) : null,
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
        TRNavigationSection(
          label: Semantics(header: true, child: Text(context.l10n.settingsAbout)),
          child: VersionButton(session: session),
        ),
      ],
    ),
  );
}

class _SettingsBack extends StatelessWidget {
  const _SettingsBack();
  @override
  Widget build(BuildContext context) => TRIconButton(
    uiSize: TRUiSize.sm,
    appearance: TRAppearance.ghost,
    label: context.l10n.commonBack,
    icon: const Icon(LucideIcons.arrowLeft),
    onPressed: () => HomeShell.leaveSettings(context),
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TRPaneHeader(leading: const _SettingsBack(), title: Text(context.l10n.settingsTitle)),
        Expanded(child: SettingsCategoryList(session: session, compact: true)),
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
      SettingsCategory.instructions => InstructionsPage(session: session, leading: leading),
      SettingsCategory.developer => DeveloperPage(
        session: session,
        leading: leading,
        initialId: GoRouterState.of(context).uri.queryParameters['conversation'],
      ),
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
    if (_error != null) setState(() => _error = null);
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
        title: Text(context.l10n.mcpRemovePrompt((p.name).toString())),
        description: Text(context.l10n.providerRemoveHint),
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
    if (mounted && ok == true) await _change(() => _api.deleteProvider(p.id));
  }

  Widget _providers(LlmProviders c) => Section(
    title: context.l10n.providerDefault,
    description: context.l10n.providerDefaultHint,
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
                    TRText(
                      p.legacy ? context.l10n.providerInitial : p.name,
                      weight: TRTextWeight.medium,
                      truncate: true,
                    ),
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
                TRText(context.l10n.commonDefault, color: TRTextColor.muted)
              else
                TRButton(
                  appearance: TRAppearance.outline,
                  onPressed: _saving ? null : () => _change(() => _api.selectProvider(p.id)),
                  child: Text(context.l10n.providerUse),
                ),
              if (!p.legacy && !_saving)
                TRMenu.icon(
                  label: context.l10n.commonOptions((p.name).toString()),
                  icon: const Icon(LucideIcons.ellipsis),
                  menuChildren: [
                    TRMenuItem(
                      leadingIcon: const Icon(LucideIcons.pencil),
                      onPressed: () => _edit(p),
                      child: Text(context.l10n.providerEdit),
                    ),
                    if (p.id != c.defaultId)
                      TRMenuItem(
                        leadingIcon: const Icon(LucideIcons.trash2),
                        onPressed: () => _remove(p),
                        child: Text(context.l10n.commonRemove),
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
        title: Text(context.l10n.settingsModel),
        actions: [
          TRButton(
            intent: TRIntent.primary,
            leading: const Icon(LucideIcons.plus),
            onPressed: connections == null || _saving ? null : () => _edit(),
            child: Text(context.l10n.providerAdd),
          ),
        ],
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        if (_error != null) ErrorAlert(_error!),
        if (connections != null) _providers(connections),
        if (connections == null && _error != null)
          TRButton(onPressed: _load, child: Text(context.l10n.routerRetry)),
        if (connections == null && _error == null)
          Section(
            title: context.l10n.providerDefault,
            description: context.l10n.providerDefaultHint,
            child: LoadingRegion(
              child: Column(
                spacing: TRSpacing.medium,
                children: [
                  for (final width in const [.5, .32])
                    Row(
                      spacing: TRSpacing.small,
                      children: [
                        Expanded(child: Column(children: [LoadingLine(width), LoadingLine(width + .2)])),
                        LoadingSlot(TRButton(onPressed: null, child: Text(context.l10n.providerUse))),
                      ],
                    ),
                ],
              ),
            ),
          ),
        if (connections != null &&
            connections.providers.any((p) => p.legacy && p.id == connections.defaultId))
          Section(
            title: context.l10n.providerInitial,
            description: switch (_saved?.keySource) {
              'custom' => context.l10n.settingsUsesYourSavedAPIKeyLeaveThe,
              'server' => context.l10n.settingsUsesTheServerSAPIKeyEnter,
              null => null,
              _ => context.l10n.settingsEnterTheProviderURLAndAnAPI,
            },
            footer: [
              ListenableBuilder(
                listenable: Listenable.merge([llm?.baseUrl, llm?.apiKey, llm?.model]),
                builder: (context, _) => TRButton(
                  intent: TRIntent.primary,
                  loading: _saving,
                  onPressed: _saving || !_hasChanges ? null : _save,
                  child: Text(context.l10n.settingsSaveChanges),
                ),
              ),
            ],
            child: llm == null
                ? LoadingRegion(
                    child: Column(
                      spacing: TRSpacing.large,
                      children: [
                        LoadingField(label: context.l10n.modelUrl),
                        LoadingField(label: context.l10n.modelKey),
                        LoadingField(label: context.l10n.modelName),
                      ],
                    ),
                  )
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
    if (_error != null) setState(() => _error = null);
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
              ? _error != null
                    ? TRButton(onPressed: _load, child: Text(context.l10n.routerRetry))
                    : LoadingRegion(
                        child: LoadingIdentities(
                          icon: const Icon(LucideIcons.monitor, size: 18),
                          actions: [
                            LoadingSlot(TRButton(onPressed: null, child: Text(context.l10n.settingsRevoke))),
                          ],
                        ),
                      )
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
        if (session.status?.oidcOnly != true)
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
                  "${s.authMethod == 'oidc' ? 'OIDC' : context.l10n.authPassword} · ${context.l10n.settingsSessionActivity(context.l10n.relativeTime(s.lastSeen), context.l10n.relativeTime(s.createdAt))}",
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
    if (n.contains('browser') || n.contains('web') || n.contains('브라우저') || n.contains('ブラウザ')) {
      return LucideIcons.globe;
    }
    if (n.contains('android') ||
        n.contains('iphone') ||
        n.contains('phone') ||
        n.contains('휴대전화') ||
        n.contains('スマートフォン')) {
      return LucideIcons.smartphone;
    }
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
