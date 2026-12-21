import '../live_resources.dart';
import '../queries.dart';
import '../device/window_frame.dart';
import '../settings_framework.dart';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/model_picker.dart';
import '../core_client.dart';
import '../editor.dart';
import '../router.dart';
import '../session.dart';
import '../demo/demo_session.dart';
import '../loading.dart';
import '../widgets.dart';
import 'environments_page.dart';
import 'home_shell.dart';
import 'instructions_page.dart';
import 'developer_page.dart';
import 'about_page.dart';
import 'mcp_page.dart';
import 'policy_page.dart';
import 'provider_dialog.dart';
import 'pods_page.dart';
import 'capsules_page.dart';
import 'archive_page.dart';
import 'files_page.dart';
import 'notes_page.dart';
import 'subagents_page.dart';
import 'schedules_page.dart';
import 'skills_page.dart';
import 'this_device_page.dart';
import 'vault_page.dart';

enum _SettingsGroup {
  unum,
  features,
  workspace,
  security,
  app;

  String label(AppLocalizations l) => switch (this) {
    _SettingsGroup.unum => l.settingsUnum,
    _SettingsGroup.features => l.settingsFeatures,
    _SettingsGroup.workspace => l.settingsWorkspace,
    _SettingsGroup.security => l.settingsSecurity,
    _SettingsGroup.app => l.settingsApp,
  };
}

enum SettingsCategory {
  model(_SettingsGroup.unum, LucideIcons.sparkles),
  instructions(_SettingsGroup.unum, LucideIcons.notebook),
  skills(_SettingsGroup.unum, LucideIcons.bookOpenText),
  subagents(_SettingsGroup.unum, LucideIcons.network),
  notes(_SettingsGroup.features, LucideIcons.notebook),
  scheduledTasks(_SettingsGroup.features, LucideIcons.calendarClock),
  pods(_SettingsGroup.features, LucideIcons.box),
  capsules(_SettingsGroup.features, LucideIcons.blocks),
  environments(_SettingsGroup.workspace, LucideIcons.server),
  mcp(_SettingsGroup.workspace, LucideIcons.plug),
  files(_SettingsGroup.workspace, LucideIcons.folder),
  archive(_SettingsGroup.workspace, LucideIcons.archive),
  policy(_SettingsGroup.security, LucideIcons.shieldCheck),
  vault(_SettingsGroup.security, LucideIcons.lockKeyhole),
  account(_SettingsGroup.security, LucideIcons.userRound),
  thisDevice(_SettingsGroup.app, LucideIcons.smartphone),
  about(_SettingsGroup.app, LucideIcons.info),
  developer(_SettingsGroup.app, LucideIcons.code);

  const SettingsCategory(this._group, this.icon);
  final _SettingsGroup _group;
  final IconData icon;
  String label(AppLocalizations l) => switch (this) {
    SettingsCategory.instructions => l.customInstructions,
    SettingsCategory.developer => l.developerOptions,
    SettingsCategory.model => l.settingsModel,
    SettingsCategory.skills => l.settingsSkills,
    SettingsCategory.mcp => l.settingsMcp,
    SettingsCategory.pods => l.settingsPods,
    SettingsCategory.capsules => l.settingsCapsules,
    SettingsCategory.notes => l.notesTitle,
    SettingsCategory.subagents => l.settingsSubagents,
    SettingsCategory.scheduledTasks => l.schedulesTitle,
    SettingsCategory.vault => l.settingsVault,
    SettingsCategory.files => l.settingsFiles,
    SettingsCategory.archive => l.archiveTitle,
    SettingsCategory.environments => l.settingsEnvironments,
    SettingsCategory.thisDevice => l.settingsThisDevice,
    SettingsCategory.policy => l.settingsPolicy,
    SettingsCategory.account => l.settingsAccount,
    SettingsCategory.about => l.settingsAbout,
  };

  // Exhaustive by design: every category needs localized guidance.
  String description(AppLocalizations l) => switch (this) {
    SettingsCategory.model => l.settingsModelDescription,
    SettingsCategory.instructions => l.settingsInstructionsDescription,
    SettingsCategory.skills => l.settingsSkillsDescription,
    SettingsCategory.subagents => l.settingsSubagentsDescription,
    SettingsCategory.notes => l.settingsNotesDescription,
    SettingsCategory.scheduledTasks => l.settingsScheduledTasksDescription,
    SettingsCategory.capsules => l.settingsCapsulesDescription,
    SettingsCategory.environments => l.settingsEnvironmentsDescription,
    SettingsCategory.mcp => l.settingsMcpDescription,
    SettingsCategory.files => l.settingsFilesDescription,
    SettingsCategory.archive => l.settingsArchiveDescription,
    SettingsCategory.policy => l.settingsPolicyDescription,
    SettingsCategory.vault => l.settingsVaultDescription,
    SettingsCategory.account => l.settingsAccountDescription,
    SettingsCategory.thisDevice => l.settingsThisDeviceDescription,
    SettingsCategory.about => l.settingsAboutDescription,
    SettingsCategory.developer => l.settingsDeveloperDescription,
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
      navigationPane: _SettingsIndex(
        session: session,
        selected: location == Routes.settings ? SettingsCategory.values.first : selected,
      ),
      contentPane: TRUiDensityScope.of(context) == TRUiDensity.comfortable
          ? child
          : TRUiDensityScope(controlSize: TRUiSize.md, child: child),
    );
  }
}

class _SettingsIndex extends StatelessWidget {
  const _SettingsIndex({required this.session, this.selected});
  final AppSession session;
  final SettingsCategory? selected;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return WindowPane(
      header: TRPaneHeader.standard(
        leadingAlignment: WindowPane.integrated(context)
            ? TRPaneHeaderLeadingAlignment.box
            : TRPaneHeaderLeadingAlignment.glyph,
        leading: TRPaneLeading.custom(
          WindowPane.integrated(context)
              ? WindowPane.leading(const _SettingsBack(), paneWidth: TRMeasurements.measureLg)
              : const _SettingsBack(),
        ),
        title: TRPaneTitle.text(l.settingsTitle),
        paneActions: [
          TRPaneAction(
            iconOnly: true,
            label: l.settingsSearch,
            icon: LucideIcons.search,
            onPressed: () => context.go(Routes.settingsSearch),
          ),
        ],
      ),
      body: SettingsCategoryList(
        session: session,
        compact: TRAdaptiveLayoutScope.of(context).widthClass == TRAdaptiveWidthClass.compact,
        selected: selected,
      ),
    );
  }
}

class SettingsSearchPage extends StatefulWidget {
  const SettingsSearchPage({required this.session, super.key});
  final AppSession session;
  @override
  State<SettingsSearchPage> createState() => _SettingsSearchPageState();
}

class _SettingsSearchPageState extends State<SettingsSearchPage> {
  final input = TextEditingController();
  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SettingsPage(
    pattern: const Workspace([]),
    leading: const SettingsUp(),
    heading: SettingsHeading.secondary(context.l10n.settingsSearch),
    searchBar: SettingsSearch.live(
      controller: input,
      autofocus: true,
      placeholder: context.l10n.settingsSearch,
      onChanged: (_) => setState(() {}),
    ),
    children: [SettingsCategoryList(session: widget.session, compact: true, query: input.text)],
  );
}

class SettingsCategoryList extends StatelessWidget {
  final AppSession session;
  const SettingsCategoryList({
    required this.session,
    this.selected,
    this.compact = false,
    this.query,
    super.key,
  });
  final String? query;
  bool matches(SettingsCategory c, AppLocalizations l) {
    if (c == SettingsCategory.developer && !session.developer) return false;
    final term = query?.trim().toLowerCase() ?? '';
    if (term.isEmpty) return true;
    final keywords = switch (c) {
      SettingsCategory.account => [
        l.settingsDevices,
        if (session.status?.oidcOnly != true) l.settingsChangePassword,
        l.settingsSignOut,
      ],
      SettingsCategory.thisDevice => [
        l.settingsLanguage,
        l.chatGroupTools,
        if (session.activity.alerts.supported) ...[l.alertSettings, l.alertEnabled, l.alertShowTitle],
      ],
      SettingsCategory.model => [l.providerList, l.providerDefault],
      SettingsCategory.about => [l.authAddress, l.appVersionLabel],
      SettingsCategory.files => [l.filesRetention],
      SettingsCategory.archive => [l.archiveRetention, l.manageArchive],
      SettingsCategory.policy => [l.policyAdvancedPermissions],
      SettingsCategory.notes => [l.notesAccess],
      SettingsCategory.subagents => [l.agentsEnable, l.agentsDelegation],
      SettingsCategory.scheduledTasks => [l.schedulesEnable, l.schedulesAccess],
      SettingsCategory.mcp => [l.mcpServers, l.mcpAddServer],
      SettingsCategory.environments => [l.environmentsAddEnvironment, l.environmentDisconnect],
      SettingsCategory.skills => [l.skillsNewSkill, l.skillsImport],
      SettingsCategory.vault => [l.vaultStoredCredentials, l.vaultAPIToken],
      SettingsCategory.pods => const [],
      SettingsCategory.capsules => [l.capsuleTools, l.sourceFiles],
      SettingsCategory.developer => [l.promptInspector, l.demoTitle],
      SettingsCategory.instructions => [l.instructionsEnable],
    };
    return [c.label(l), c._group.label(l), ...keywords].any((s) => s.toLowerCase().contains(term));
  }

  final SettingsCategory? selected;

  Widget _categoryGroup(List<TRNavigationRow> rows) =>
      compact ? TRSettingsGroup(children: rows) : TRNavigationGroup(children: rows);

  /// Phone rows push the category instead of switching the adjacent pane.
  final bool compact;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (context, _) {
      final groups = <Widget>[
        if (!SettingsCategory.values.any((c) => matches(c, context.l10n)))
          TRText(context.l10n.settingsNoMatch, color: TRTextColor.muted),
        for (final group in _SettingsGroup.values)
          if (SettingsCategory.values.any((c) => c._group == group && matches(c, context.l10n)))
            TRNavigationSection(
              label: Semantics(header: true, child: Text(group.label(context.l10n))),
              child: _categoryGroup([
                for (final c in SettingsCategory.values.where(
                  (c) => c._group == group && matches(c, context.l10n),
                ))
                  TRNavigationRow(
                    leading: Icon(c.icon),
                    label: Text(c.label(context.l10n)),
                    // A chevron promises a deeper page: true on phones, where the
                    // category is pushed; beside the content it switches in place.
                    disclosure: compact,
                    selected: c == selected,
                    // `go`, not `push`: /settings/<category> is a child route, so the
                    // router stacks it over the list (with the push transition) and the
                    // address bar and browser history follow.
                    onPressed: () => context.go(Routes.settingsCategory(c)),
                  ),
              ]),
            ),
      ];
      if (query != null) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: TRSpacing.large,
          children: groups,
        );
      }
      return TRNavigationPane(topInset: TRFloatingPane.topInsetOf(context), children: groups);
    },
  );
}

class _SettingsBack extends StatelessWidget {
  const _SettingsBack();
  @override
  Widget build(BuildContext context) => TRIconButton(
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
    return _SettingsIndex(session: session);
  }
}

/// Always pop the same nested navigator as platform Back. The split-pane
/// sidebar has a separate exit action because it belongs to the shell.
class SettingsUp extends StatelessWidget {
  const SettingsUp({this.label, super.key});
  final String? label;
  @override
  Widget build(BuildContext context) => TRIconButton(
    appearance: TRAppearance.ghost,
    label: label ?? context.l10n.commonBack,
    icon: const Icon(LucideIcons.arrowLeft),
    onPressed: () => Navigator.of(context).maybePop(),
  );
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
    leading: SettingsUp(label: context.l10n.settingsBackToSkills),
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
    final leading = compact ? SettingsUp(label: context.l10n.settingsBackToSettings) : null;
    return switch (category) {
      SettingsCategory.instructions => InstructionsPage(session: session, leading: leading),
      SettingsCategory.developer => DeveloperPage(session: session, leading: leading),
      SettingsCategory.model => ModelSettings(session: session, leading: leading),
      SettingsCategory.environments => EnvironmentsPage(
        session: session,
        onUnauthorized: session.unauthorized,
        leading: leading,
      ),
      SettingsCategory.pods => PodsPage(session: session, leading: leading),
      SettingsCategory.capsules => CapsulesSettings(session: session, leading: leading),
      SettingsCategory.files => FilesSettings(session: session, leading: leading),
      SettingsCategory.archive => ArchiveSettings(session: session, leading: leading),
      SettingsCategory.subagents => SubagentsPage(session: session, leading: leading),
      SettingsCategory.scheduledTasks => SchedulesPage(session: session, leading: leading),
      SettingsCategory.notes => NotesPage(session: session, leading: leading),
      SettingsCategory.skills => SkillsSettings(session: session, leading: leading),
      SettingsCategory.mcp => McpSettings(session: session, leading: leading),
      SettingsCategory.vault => VaultSettings(session: session, leading: leading),
      SettingsCategory.policy => PolicySettings(session: session, leading: leading),
      SettingsCategory.thisDevice => ThisDeviceSettings(session: session, leading: leading),
      SettingsCategory.about => AboutPage(session: session, leading: leading),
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

class _ModelSettingsState extends State<ModelSettings> with SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  late final CoreApi _api = widget.session.api;
  LlmProviders? _connections;

  @override
  void initState() {
    super.initState();
    _connections = widget.session.queries.peek(Queries.providers);
    watchResources(widget.session, {'providers'}, () async {
      if (busy || ModalRoute.isCurrentOf(context) == false) throw const RetryResource();
      await _load();
      if (error != null) throw const RetryResource();
    });
    _load();
  }

  Future<void> _load() => run(() async {
    final connections = await widget.session.queries.fetch(Queries.providers);
    if (!mounted) return;
    _connections = connections;
    widget.session.onScenario(context, 'model.create', () => _edit());
    if (connections.providers.isNotEmpty) {
      widget.session.onScenario(context, 'model.edit', () => _edit(connections.providers.first));
    }
  });
  Future<void> _change(Future<LlmProviders> Function() update) => run(() async {
    _connections = await update();
  });

  Future<void> _edit([LlmProviderView? provider]) async {
    final result = await showTREditor<LlmProviders>(
      context: context,
      builder: (_) =>
          ProviderDialog(session: widget.session, presets: _connections!.presets, provider: provider),
    );
    if (result != null && mounted) setState(() => _connections = result);
  }

  Future<void> _remove(LlmProviderView p) async {
    final ok = await confirmSettingsDanger(
      context,
      title: context.l10n.mcpRemovePrompt((p.name).toString()),
      action: context.l10n.commonRemove,
      description: context.l10n.providerRemoveHint,
    );
    if (mounted && ok == true) await _change(() => _api.deleteProvider(p.id));
  }

  /// One select for the default model. New chats start with it, and a chat
  /// moves to it only when its provider is removed.
  Widget _defaultModel(LlmProviders c) {
    final p = c.providers.where((p) => p.id == c.defaultId).firstOrNull;
    return ModelSelect(
      key: ValueKey(c.providers.map((p) => '${p.id}:${p.name}:${p.model}').join('|')),
      session: widget.session,
      label: context.l10n.providerDefault,
      enabled: !busy,
      value: p == null ? null : (provider: p.id, model: p.model),
      onChanged: (choice) => _change(() => _api.setDefaultModel(choice.provider, choice.model)),
    );
  }

  Widget _providers(LlmProviders? c) {
    final l = context.l10n;
    return TRNavigationSection(
      label: Semantics(header: true, child: Text(l.providerList)),
      child: c == null
          ? const LoadingRegion(
              child: TRSettingsGroup(
                children: [
                  TRNavigationRow.staticContent(
                    leading: Icon(LucideIcons.server),
                    label: LoadingLine(.5),
                    description: LoadingLine(.7),
                    trailing: loadingMenu,
                  ),
                ],
              ),
            )
          : TRSettingsGroup(
              children: [
                for (final p in c.providers)
                  TRNavigationRow(
                    leading: const Icon(LucideIcons.server),
                    label: Text(p.name),
                    description: Text(
                      [if (p.id == c.defaultId) l.commonDefault, p.baseUrl].join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    disclosure: false,
                    onPressed: busy ? null : () => _edit(p),
                    trailing: busy
                        ? null
                        : TRMenu.icon(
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
                  ),
              ],
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final connections = _connections;
    return SettingsPage(
      pattern: Collection(
        create: (label: context.l10n.providerAdd, invoke: connections == null || busy ? null : () => _edit()),
      ),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.model),
      error: error,
      retry: connections == null ? _load : null,
      children: [
        if (connections != null && connections.providers.isEmpty)
          SettingsEmptyState.action(
            context.l10n.providerAdd,
            description: context.l10n.setupChatHint,
            onPressed: busy ? null : () => _edit(),
          ),
        if (connections != null && connections.providers.isNotEmpty) ...[
          _defaultModel(connections),
          _providers(connections),
        ],

        if (connections == null && error == null) ...[
          LoadingRegion(
            child: TRSettingsGroup(
              children: [
                TRNavigationRow.staticContent(
                  label: Text(context.l10n.providerDefault),
                  description: const LoadingLine(.5),
                ),
              ],
            ),
          ),
          _providers(null),
        ],
      ],
    );
  }
}

/// Signed-in Unum clients and browsers.
class AccountSettings extends StatefulWidget {
  const AccountSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<AccountSettings> createState() => _AccountSettingsState();
}

class _AccountSettingsState extends State<AccountSettings> with LiveResources {
  late final CoreApi _api = widget.session.api;
  List<SessionInfo>? _sessions;
  String? _error;

  @override
  void initState() {
    super.initState();
    _sessions = widget.session.queries.peek(Queries.sessions);
    _showDevices(widget.session.queries.peek(Queries.devices) ?? []);
    watchResources(widget.session, {'sessions'}, () async {
      if (_revoking.isNotEmpty || _loading) throw const RetryResource();
      await _load();
      if (_error != null) throw const RetryResource();
    });
    _load();
  }

  Map<String, List<OnlineDevice>> _online = {};
  bool _loading = false;
  final _requesting = <String>{};

  void _showDevices(List<OnlineDevice> devices) {
    final online = <String, List<OnlineDevice>>{};
    for (final device in devices) {
      (online[device.session] ??= []).add(device);
    }
    if (mounted) setState(() => _online = online);
  }

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    void failed(String e) {
      if (mounted) setState(() => _error = e);
    }

    try {
      // Session management must still work if the online list is unavailable.
      await Future.wait([
        _guard(widget.session, failed, () async {
          final previous = _sessions;
          final sessions = await widget.session.queries.fetch(Queries.sessions);
          if (mounted && previous == _sessions) setState(() => _sessions = sessions);
        }),
        _guard(
          widget.session,
          (e) {
            _online = {};
            failed(e);
          },
          () async {
            final devices = await widget.session.queries.fetch(Queries.devices);
            _showDevices(devices);
          },
        ),
      ]);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _requestUpdate(OnlineDevice device) async {
    final l = context.l10n;
    final approved = await confirmSettingsDanger(
      context,
      title: l.updateDeviceTitle(device.name),
      description: l.updateDeviceHint,
      action: l.updateInstall,
    );
    if (!mounted || !approved || _requesting.contains(device.id)) return;
    setState(() => _requesting.add(device.id));
    try {
      await _guard(
        widget.session,
        (e) {
          if (mounted) setState(() => _error = e);
        },
        () async {
          await _api.requestDeviceUpdate(device.id);
          if (!mounted) return;
          TRToast.show(context, message: l.updateQueued, variant: TRStatusVariant.success);
          await _load();
        },
      );
    } finally {
      if (mounted) setState(() => _requesting.remove(device.id));
    }
  }

  final _revoking = <String>{};
  Future<void> _revoke(SessionInfo s) async {
    if (s.current || _revoking.contains(s.id)) return;
    final l = context.l10n;
    final approved = await confirmSettingsDanger(
      context,
      title: l.settingsRevokeTitle(s.name),
      action: l.settingsRevoke,
      description: l.settingsRevokeHint,
    );
    if (!mounted || approved != true) return;
    setState(() => _revoking.add(s.id));
    try {
      await _guard(
        widget.session,
        (e) {
          if (mounted) setState(() => _error = e);
        },
        () async {
          await _api.revokeSession(s.id);
          if (!mounted) return;
          setState(() => _sessions = _sessions?.where((item) => item.id != s.id).toList());
          TRToast.show(context, message: l.settingsSignedOutDevice(s.name), variant: TRStatusVariant.success);
          await _load();
        },
      );
    } finally {
      if (mounted) setState(() => _revoking.remove(s.id));
    }
  }

  Future<void> _changePassword(BuildContext context) async {
    final changed = await showTREditor<bool>(
      context: context,
      builder: (_) => _PasswordDialog(api: _api),
    );
    if (changed == true && context.mounted) {
      TRToast.show(context, message: context.l10n.settingsPasswordChanged, variant: TRStatusVariant.success);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final sessions = _sessions;
    return SettingsPage(
      pattern: const Detail(),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.account),
      error: _error,
      retry: _load,
      children: [
        TRSettingsGroup(
          children: [
            if (widget.session.status?.oidcOnly != true)
              TRNavigationRow(
                leading: const Icon(LucideIcons.keyRound),
                label: Text(l.settingsChangePassword),
                onPressed: () => _changePassword(context),
              ),
            TRNavigationRow(
              leading: const Icon(LucideIcons.logOut),
              label: TRText.inherit(l.settingsSignOut, color: TRTextColor.danger),
              disclosure: false,
              onPressed: widget.session.signOut,
            ),
          ],
        ),

        if (sessions != null || _error == null)
          TRNavigationSection(
            label: Semantics(header: true, child: Text(l.settingsDevices)),
            child: sessions == null
                ? const LoadingRegion(
                    child: TRSettingsGroup(
                      children: [
                        TRNavigationRow.staticContent(
                          leading: Icon(LucideIcons.monitor),
                          label: LoadingLine(.5),
                          description: LoadingLine(.75),
                        ),
                      ],
                    ),
                  )
                : TRSettingsGroup(
                    children: [
                      for (final current in [true, false])
                        for (final s in sessions.where((s) => s.current == current))
                          _deviceRow(l, s, _online[s.id] ?? const []),
                    ],
                  ),
          ),
      ],
    );
  }

  TRNavigationRow _deviceRow(AppLocalizations l, SessionInfo s, List<OnlineDevice> online) {
    final targets = online.where((d) => d.updateState != null).toList();
    final onRevoke = _loading || _revoking.contains(s.id) ? null : () => _revoke(s);
    final lines = [
      l.settingsLastActivity(l.relativeTime(s.lastSeen)),
      for (final d in online)
        [
          if (online.length > 1) d.name,
          if (d.appVersion.isNotEmpty) 'Unum ${d.appVersion}',
          ?_updateStatus(l, d.updateState),
        ].join(' · '),
    ];
    return TRNavigationRow.staticContent(
      leading: Icon(_deviceIcon(s.name)),
      label: Text(s.current ? '${s.name} · ${l.settingsThisDevice}' : s.name),
      description: TRTooltip(
        message:
            "${s.authMethod == 'oidc' ? 'OIDC' : l.authPassword} · ${l.settingsSessionActivity(l.relativeTime(s.lastSeen), l.relativeTime(s.createdAt))}",
        child: Text(lines.where((line) => line.isNotEmpty).join('\n')),
      ),
      trailing: targets.isNotEmpty
          ? TRMenu.icon(
              label: l.commonOptions(s.name),
              icon: const Icon(LucideIcons.ellipsis),
              menuChildren: [
                for (final d in targets)
                  TRMenuItem(
                    leadingIcon: const Icon(LucideIcons.download),
                    onPressed: _loading || _requesting.contains(d.id) || _revoking.contains(s.id)
                        ? null
                        : () => _requestUpdate(d),
                    child: Text(online.length > 1 ? '${l.updateInstall} · ${d.name}' : l.updateInstall),
                  ),
                if (!s.current)
                  TRMenuItem(
                    leadingIcon: const Icon(LucideIcons.logOut),
                    onPressed: onRevoke,
                    child: Text(l.settingsRevoke),
                  ),
              ],
            )
          : s.current
          ? null
          : TRButton(
              appearance: TRAppearance.ghost,
              intent: TRIntent.danger,
              onPressed: onRevoke,
              child: Text(l.settingsRevoke),
            ),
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

String? _updateStatus(AppLocalizations l, String? state) => switch (state) {
  'idle' => l.updateIdle,
  'checking' => l.updateChecking,
  'current' => l.updateCurrent,
  'available' => l.updateAvailable,
  'downloading' => l.updateDownloading,
  'waiting' => l.updateWaiting,
  'installing' => l.updateInstalling,
  'failed' => l.updateDeviceFailed,
  _ => null,
};

IconData _deviceIcon(String name) {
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

  @override
  void dispose() {
    _current.dispose();
    _next.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.changePassword(_current.text, _next.text);
      if (mounted) Navigator.pop(context, true);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppEditor(
      title: Text(context.l10n.settingsChangePassword),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          TRText(context.l10n.settingsOnePasswordProtectsThisServerEveryApp),
          TRSettingsForm(
            children: [
              TRTextField(
                label: context.l10n.settingsCurrentPassword,
                controller: _current,
                textInputAction: TextInputAction.next,
                obscureText: true,
                autofocus: true,
              ),
              TRTextField(
                label: context.l10n.settingsNewPassword,
                helperText: context.l10n.setupLength,
                controller: _next,
                obscureText: true,
                onEditingComplete: _next.clearComposing,
                onSubmitted: (_) => _submit(),
              ),
            ],
          ),
          if (_error != null) ErrorAlert(_error!),
        ],
      ),

      busy: _busy,
      fields: {_current: '', _next: ''},
      primaryAction: TRButton(
        intent: TRIntent.primary,
        loading: _busy,
        onPressed: _busy ? null : _submit,
        child: Text(context.l10n.settingsChange),
      ),
    );
  }
}
