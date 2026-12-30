import '../command_lane.dart';
import '../action_roles.dart';
import '../control_sizes.dart';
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
import '../text_roles.dart';
import '../widgets.dart';
import 'environments_page.dart';
import 'home_shell.dart';
import 'global_instructions_page.dart';
import 'instructions_page.dart';
import 'chat_settings_page.dart';
import 'developer_page.dart';
import 'about_page.dart';
import 'mcp_page.dart';
import 'policy_page.dart';
import 'provider_dialog.dart';
import 'provider_flow.dart';
import 'provider_form.dart';
import 'capsules_page.dart';
import 'archive_page.dart';
import 'account_editor.dart';
import 'files_page.dart';
import 'notes_page.dart';
import 'schedules_page.dart';
import 'skills_page.dart';
import 'this_device_page.dart';
import 'browser_page.dart';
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
  instructions(_SettingsGroup.unum, LucideIcons.scrollText),
  agents(_SettingsGroup.unum, LucideIcons.bot),
  chat(_SettingsGroup.unum, LucideIcons.messageSquare),
  skills(_SettingsGroup.unum, LucideIcons.bookOpenText),
  notes(_SettingsGroup.features, LucideIcons.notebook),
  scheduledTasks(_SettingsGroup.features, LucideIcons.calendarClock),
  capsules(_SettingsGroup.features, LucideIcons.blocks),
  environments(_SettingsGroup.workspace, LucideIcons.server),
  mcp(_SettingsGroup.workspace, LucideIcons.plug),
  files(_SettingsGroup.workspace, LucideIcons.folder),
  archive(_SettingsGroup.workspace, LucideIcons.archive),
  policy(_SettingsGroup.security, LucideIcons.shieldCheck),
  vault(_SettingsGroup.security, LucideIcons.lockKeyhole),
  browser(_SettingsGroup.security, LucideIcons.globe),
  account(_SettingsGroup.security, LucideIcons.userRound),
  thisDevice(_SettingsGroup.app, LucideIcons.smartphone),
  about(_SettingsGroup.app, LucideIcons.info),
  developer(_SettingsGroup.app, LucideIcons.code);

  // Capsules retain their heading metadata, but live in the main library.
  static final destinations = values.where((c) => c != capsules);

  const SettingsCategory(this._group, this.icon);
  final _SettingsGroup _group;
  final IconData icon;
  String label(AppLocalizations l) => switch (this) {
    SettingsCategory.instructions => l.instructionsGlobal,
    SettingsCategory.agents => l.profileAgents,
    SettingsCategory.chat => l.settingsChat,
    SettingsCategory.developer => l.developerOptions,
    SettingsCategory.model => l.settingsModel,
    SettingsCategory.skills => l.settingsSkills,
    SettingsCategory.mcp => l.settingsMcp,
    SettingsCategory.capsules => l.settingsCapsules,
    SettingsCategory.notes => l.notesTitle,
    SettingsCategory.scheduledTasks => l.schedulesTitle,
    SettingsCategory.vault => l.settingsVault,
    SettingsCategory.browser => l.settingsBrowser,
    SettingsCategory.files => l.settingsFiles,
    SettingsCategory.archive => l.archiveTitle,
    SettingsCategory.environments => l.settingsEnvironments,
    SettingsCategory.thisDevice => l.settingsThisDevice,
    SettingsCategory.policy => l.settingsPolicy,
    SettingsCategory.account => l.settingsAccount,
    SettingsCategory.about => l.settingsAbout,
  };

  // Keep category descriptions for search only.
  String description(AppLocalizations l) => switch (this) {
    SettingsCategory.model => l.settingsModelDescription,
    SettingsCategory.instructions => l.instructionsGlobalHint,
    SettingsCategory.agents => l.settingsInstructionsDescription,
    SettingsCategory.chat => l.settingsChatDescription,
    SettingsCategory.skills => l.settingsSkillsDescription,
    SettingsCategory.notes => l.settingsNotesDescription,
    SettingsCategory.scheduledTasks => l.settingsScheduledTasksDescription,
    SettingsCategory.capsules => l.settingsCapsulesDescription,
    SettingsCategory.environments => l.settingsEnvironmentsDescription,
    SettingsCategory.mcp => l.settingsMcpDescription,
    SettingsCategory.files => l.settingsFilesDescription,
    SettingsCategory.archive => l.settingsArchiveDescription,
    SettingsCategory.policy => l.settingsPolicyDescription,
    SettingsCategory.vault => l.settingsVaultDescription,
    SettingsCategory.browser => l.settingsBrowserDescription,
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
        selected: location == Routes.settings ? SettingsCategory.destinations.first : selected,
      ),
      contentPane: TRUiDensityScope.of(context) == TRUiDensity.comfortable
          ? child
          : TRUiDensityScope(controlSize: UnumSize.desktopChrome, child: child),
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
      keepTitle: true,
      titleSurface: false,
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

bool _canUsePassword(AppSession session, AccountInfo? account) =>
    session.status?.oidcOnly == false && account?.hasPassword == true;

String _methods(AppLocalizations l, AccountInfo account) =>
    [if (account.hasPassword) l.authPassword, if (account.hasOidc) 'OIDC'].join(' + ');

class SettingsSearchPage extends StatefulWidget {
  const SettingsSearchPage({required this.session, super.key});
  final AppSession session;
  @override
  State<SettingsSearchPage> createState() => _SettingsSearchPageState();
}

class _SettingsSearchPageState extends State<SettingsSearchPage> {
  late final _account = widget.session.api.me();
  final input = TextEditingController();
  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SettingsPage(
    pattern: const Workspace([]),
    heading: SettingsHeading.secondary(context.l10n.settingsSearch),
    tools: BrowseTools.standalone(
      controller: input,
      toggle: () => Navigator.of(context).maybePop(),
      placeholder: context.l10n.settingsSearch,
      changed: (_) => setState(() {}),
    ),
    children: [
      FutureBuilder<AccountInfo>(
        future: _account,
        builder: (_, snapshot) => SettingsCategoryList(
          session: widget.session,
          compact: true,
          query: input.text,
          account: snapshot.data,
        ),
      ),
    ],
  );
}

class SettingsCategoryList extends StatelessWidget {
  final AppSession session;
  const SettingsCategoryList({
    required this.session,
    this.selected,
    this.compact = false,
    this.query,
    this.account,
    super.key,
  });
  final String? query;
  final AccountInfo? account;
  bool matches(SettingsCategory c, AppLocalizations l) {
    if (c == SettingsCategory.capsules) return false;
    if (c == SettingsCategory.developer && !session.developer) return false;
    final term = query?.trim().toLowerCase() ?? '';
    if (term.isEmpty) return true;
    final keywords = switch (c) {
      SettingsCategory.account => [
        l.accountProfile,
        l.authEmail,
        l.settingsDevices,
        l.accountMethods,
        if (account?.hasOidc == true) 'OIDC',
        if (_canUsePassword(session, account)) l.settingsChangePassword,
        if (account?.role == AccountRole.admin) ...[
          l.accountUsers,
          if (session.status?.oidcOnly == false) l.accountCreate,
        ],
        l.settingsSignOut,
      ],
      SettingsCategory.thisDevice => [
        l.settingsLanguage,
        l.chatPageTurns,
        l.chatGroupTools,
        if (session.activity.alerts.supported) ...[l.alertSettings, l.alertEnabled, l.alertShowTitle],
      ],
      SettingsCategory.model => [l.providerList, l.providerDefault, l.modelKey, l.modelProvider],
      SettingsCategory.about => [l.authAddress, l.appVersionLabel],
      SettingsCategory.files => [l.filesRetention],
      SettingsCategory.archive => [l.archiveRetention, l.manageArchive],
      SettingsCategory.policy => [
        l.permTools,
        l.permSkills,
        l.capsulePermissionTitle,
        l.policyModeLabel,
        l.profileInherit,
        l.permAllow,
        l.policySmart,
        l.permAsk,
        l.permDeny,
        l.permWrite,
        l.permRead,
      ],
      SettingsCategory.notes => [l.notesAccess],
      SettingsCategory.scheduledTasks => [l.schedulesEnable, l.schedulesAccess],
      SettingsCategory.mcp => [l.mcpServers, l.mcpAddServer],
      SettingsCategory.environments => [
        l.environmentsAddEnvironment,
        l.environmentDisconnect,
        l.environmentsConnectYourComputer,
      ],
      SettingsCategory.skills => [l.skillsNewSkill, l.skillsImport],
      SettingsCategory.browser => [
        l.directBrowser,
        l.directBrowserOpen,
        l.browserProfiles,
        l.browserNewProfile,
        l.browserLogins,
        l.browserClearAction,
        l.browserResetAction,
      ],
      SettingsCategory.vault => [l.vaultStoredCredentials, l.vaultAPIToken],
      SettingsCategory.capsules => <String>[],
      SettingsCategory.developer => [
        l.demoTitle,
        l.settingsPrompts,
        l.promptSystem,
        for (final group in const ['compaction', 'goal', 'continuation', 'background', 'attachments'])
          l.promptReferenceGroup(group),
        'compaction',
        'compact',
        l.promptAdd,
        l.promptVariables,
        l.promptResetAll,
        'system prompt',
        'prompt',
      ],
      SettingsCategory.chat => [
        l.chatSteer,
        l.sendModeSteer,
        l.sendModeQueue,
        l.sendModeInterrupt,
        'interrupt',
        l.chatQueueTitle,
        l.chatDefaultSend,
        l.chatQueueHint,
        l.chatAllTogether,
        l.chatOneAtATime,
        'steering',
        'follow-up',
        'queue',
      ],
      SettingsCategory.instructions => [l.customInstructions, l.instructionsAgentEditGlobal],
      SettingsCategory.agents => [
        l.profileDefault,
        l.profileDelegate,
        l.subagentTitle,
        l.customInstructions,
        l.instructionsEnable,
        l.permTools,
        l.permSkills,
        l.capsulePermissionTitle,
      ],
    };
    // Match the words people see in page introductions, not only the product
    // name for each feature. Do not index credentials or user content.
    String normalize(String value) => value.toLowerCase().replaceAll(RegExp(r'\s+'), '');
    final needle = normalize(term);
    return [
      c.label(l),
      c._group.label(l),
      c.description(l),
      ...keywords,
    ].any((s) => normalize(s).contains(needle));
  }

  final SettingsCategory? selected;

  /// Phone rows push the category instead of switching the adjacent pane.
  final bool compact;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (context, _) {
      final groups = <Widget>[
        if (!SettingsCategory.destinations.any((c) => matches(c, context.l10n)))
          AppText.secondary(context.l10n.settingsNoMatch),
        for (final group in _SettingsGroup.values)
          if (SettingsCategory.destinations.any((c) => c._group == group && matches(c, context.l10n)))
            TRSettingsSection(
              title: group.label(context.l10n),
              child: TRSettingsGroup(
                children: [
                  for (final c in SettingsCategory.destinations.where(
                    (c) => c._group == group && matches(c, context.l10n),
                  ))
                    TRNavigationRow(
                      leading: Icon(c.icon),
                      label: Text(c.label(context.l10n)),
                      description: query?.trim().isNotEmpty == true
                          ? Text(c.description(context.l10n))
                          : null,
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
      ];
      if (query != null) return TRFlowColumn.pageGroups(children: groups);
      return TRNavigationPane(topInset: TRFloatingPane.topInsetOf(context), children: groups);
    },
  );
}

class _SettingsBack extends StatelessWidget {
  const _SettingsBack();
  @override
  Widget build(BuildContext context) => TRIconButton(
    appearance: AppAction.auxiliary,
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
    if (!compact) {
      return SettingsCategoryPage(session: session, category: SettingsCategory.destinations.first);
    }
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
    appearance: AppAction.auxiliary,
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
      SettingsCategory.instructions => GlobalInstructionsPage(session: session, leading: leading),
      SettingsCategory.agents => InstructionsPage(session: session, leading: leading),
      SettingsCategory.chat => ChatSettingsPage(session: session, leading: leading),
      SettingsCategory.developer => DeveloperPage(session: session, leading: leading),
      SettingsCategory.model => ModelSettings(session: session, leading: leading),
      SettingsCategory.environments => EnvironmentsPage(
        session: session,
        onUnauthorized: session.unauthorized,
        leading: leading,
      ),
      SettingsCategory.capsules => CapsulesSettings(session: session, leading: leading),
      SettingsCategory.files => FilesSettings(session: session, leading: leading),
      SettingsCategory.archive => ArchiveSettings(session: session, leading: leading),
      SettingsCategory.scheduledTasks => SchedulesPage(session: session, leading: leading),
      SettingsCategory.notes => NotesPage(session: session, leading: leading),
      SettingsCategory.skills => SkillsSettings(session: session, leading: leading),
      SettingsCategory.mcp => McpSettings(session: session, leading: leading),
      SettingsCategory.browser => BrowserSettings(session: session, leading: leading),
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

class _ModelSettingsState extends State<ModelSettings> with CommandLane, SettingsAsyncAction, LiveResources {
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

  Future<void> _load() => runRead(() async {
    final connections = await widget.session.queries.fetch(Queries.providers);
    if (!mounted) return;
    _connections = connections;
    _demo(connections);
  });
  Future<void> _change(Future<LlmProviders> Function() update) => run(() async {
    _connections = await update();
  });

  /// Opens the state a demo scenario asks for.
  void _demo(LlmProviders data) {
    final session = widget.session;
    session.onScenario(context, 'model.create', _add);
    for (final (scene, preset) in const [
      ('model.create.key', 'opencode-go'),
      ('model.create.local', 'ollama'),
      ('model.create.custom', 'custom'),
      ('model.account', 'codex'),
      ('model.account.retry', 'codex'),
      ('model.create.rejected', 'opencode-go'),
      ('model.create.unreachable', 'ollama'),
      ('model.create.default', 'opencode-go'),
      ('model.create.manual', 'opencode-go'),
    ]) {
      session.onScenario(
        context,
        scene,
        () => _add((flow) {
          flow.choose(data.presets.firstWhere((p) => p.id == preset));
          if (const {'key', 'local', 'custom', 'account'}.contains(scene.split('.').last)) return;
          flow.form!.key.text = flow.form!.callback.text = 'demo';
          flow.connect();
        }),
      );
    }
    for (final (scene, id, custom) in const [
      ('model.edit', 'demo', false),
      ('model.edit.preset', 'go', false),
      ('model.edit.local', 'ollama', false),
      ('model.edit.account', 'codex', false),
      ('model.edit.switch', 'go', true),
    ]) {
      final provider = data.providers.where((p) => p.id == id).firstOrNull;
      if (provider != null) session.onScenario(context, scene, () => _edit(provider, custom: custom));
    }
  }

  Future<LlmProviders?> _open(String id, {bool custom = false, void Function(ConnectionFlow)? onOpen}) =>
      context.push<LlmProviders>(
        Routes.detail(SettingsCategory.model, id),
        extra: (catalog: _connections!, custom: custom, onOpen: onOpen),
      );

  Future<void> _add([void Function(ConnectionFlow)? onOpen]) async {
    final previous = _connections!;
    final result = await _open('new', onOpen: onOpen);
    if (result == null || !mounted) return;
    setState(() => _connections = result);
    final known = {for (final p in previous.providers) p.id};
    final added = result.providers.where((p) => !known.contains(p.id)).lastOrNull;
    if (added != null) {
      TRToast.show(
        context,
        message: context.l10n.providerAdded(added.name),
        variant: TRStatusVariant.success,
      );
    }
  }

  Future<void> _edit(LlmProviderView provider, {bool custom = false}) async {
    final result = await _open(provider.id, custom: custom);
    if (result != null && mounted) setState(() => _connections = result);
  }

  /// One select for the default model. New chats start with it, and a chat
  /// moves to it only when its provider is removed.
  Widget _defaultModel(LlmProviders c) => ModelSelect(
    key: ValueKey(
      '${c.defaultModel}|${c.providers.map((p) => '${p.id}:${p.name}:${p.codexVersion}').join('|')}',
    ),
    session: widget.session,
    label: context.l10n.providerDefault,
    enabled: !busy,
    value: c.defaultModel,
    onChanged: (choice) => _change(() => _api.setDefaultModel(choice.provider, choice.model)),
  );

  Widget _providers(LlmProviders? c) {
    final l = context.l10n;
    return TRSettingsSection(
      title: l.providerList,
      child: c == null
          ? const LoadingRegion(
              child: TRSettingsGroup(
                children: [
                  TRNavigationRow.staticContent(
                    leading: Icon(LucideIcons.server),
                    label: LoadingLine(.5),
                    trailing: Icon(LucideIcons.chevronRight),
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
                    trailing: Text(connectionKindLabel(l, p.kind)),
                    onPressed: busy ? null : () => _edit(p),
                  ),
              ],
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final connections = _connections;
    final create = CollectionCreate(context.l10n.providerAdd, connections == null || busy ? null : _add);
    return SettingsPage(
      pattern: Collection(create: create),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.model),
      error: error,
      retry: retryRead,
      children: [
        if (connections != null && connections.providers.isEmpty)
          create.empty(description: context.l10n.setupChatHint),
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

typedef _ProviderEntry = ({LlmProviders catalog, bool custom, void Function(ConnectionFlow)? onOpen});

/// A deep link can open before the list has loaded. Pin the catalog once
/// available so live updates never replace an in-progress edit.
class ProviderSettingsPage extends StatefulWidget {
  const ProviderSettingsPage({required this.session, required this.id, required this.leading, super.key});
  final AppSession session;
  final String id;
  final Widget leading;

  @override
  State<ProviderSettingsPage> createState() => _ProviderSettingsPageState();
}

class _ProviderSettingsPageState extends State<ProviderSettingsPage> with CommandLane, SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  LlmProviders? _catalog;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_catalog != null || busy || error != null) return;
    final extra = GoRouterState.of(context).extra;
    if (extra is _ProviderEntry) _catalog = extra.catalog;
    if (_catalog == null) _load();
  }

  Future<void> _load() => runRead(() async {
    _catalog = await widget.session.queries.fetch(Queries.providers);
  });

  @override
  Widget build(BuildContext context) {
    final catalog = _catalog;
    if (catalog != null) {
      final extra = GoRouterState.of(context).extra;
      if (widget.id == 'new') {
        return AddConnectionPage(
          session: widget.session,
          catalog: catalog,
          leading: widget.leading,
          onOpen: extra is _ProviderEntry ? extra.onOpen : null,
        );
      }
      final provider = catalog.providers.where((p) => p.id == widget.id).firstOrNull;
      if (provider != null) {
        return ProviderEditor(
          key: ValueKey(provider.id),
          session: widget.session,
          provider: provider,
          leading: widget.leading,
          custom: extra is _ProviderEntry && extra.custom,
          canRemove: provider.id != catalog.defaultModel?.provider || catalog.providers.length == 1,
        );
      }
    }
    return SettingsPage(
      pattern: const Information(),
      leading: widget.leading,
      heading: SettingsHeading.secondary(context.l10n.providerList, readingColumn: true),
      error: error ?? (catalog == null ? null : context.l10n.errorResponse),
      retry: _load,
      children: [if (catalog == null && error == null) const LoadingRegion(child: LoadingLine(.5))],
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

class _AccountSettingsState extends State<AccountSettings> with CommandLane, LiveResources {
  late final CoreApi _api = widget.session.api;
  AccountInfo? _me;
  List<AccountInfo>? _users;
  String? _accountError;
  List<SessionInfo>? _sessions;
  String? _sessionError;
  String? _onlineError;
  final _actionErrors = <String, ({String name, String message})>{};

  @override
  void initState() {
    super.initState();
    _loadAccounts();
    _sessions = widget.session.queries.peek(Queries.sessions);
    _showDevices(widget.session.queries.peek(Queries.devices) ?? []);
    watchResources(widget.session, {'sessions'}, () async {
      if (commandBusy || _loading) throw const RetryResource();
      await _load();
      if (_sessionError != null || _onlineError != null) throw const RetryResource();
    });
    _load();
  }

  Map<String, List<OnlineDevice>> _online = {};
  bool _loading = false;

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
      _sessionError = null;
      _onlineError = null;
    });

    try {
      // Session management must still work if the online list is unavailable.
      await Future.wait([
        _guard(
          widget.session,
          (e) {
            if (mounted) setState(() => _sessionError = e);
          },
          () async {
            final previous = _sessions;
            final sessions = await widget.session.queries.fetch(Queries.sessions);
            if (mounted && previous == _sessions) setState(() => _sessions = sessions);
          },
        ),
        _guard(
          widget.session,
          (e) {
            if (!mounted) return;
            setState(() {
              _online = {};
              _onlineError = e;
            });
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

  Future<void> _sessionCommand(
    SessionInfo session, {
    required Future<bool> Function() confirm,
    required Future<void> Function() action,
  }) async {
    final id = session.id;
    await runCommand(
      () => _guard(
        widget.session,
        (message) {
          if (mounted) setState(() => _actionErrors[id] = (name: session.name, message: message));
        },
        () async {
          await action();
          if (mounted) await _load();
        },
      ),
      key: id,
      confirm: confirm,
      onStart: () => _actionErrors.remove(id),
    );
  }

  Future<void> _requestUpdate(SessionInfo s, OnlineDevice device) {
    final l = context.l10n;
    return _sessionCommand(
      s,
      confirm: () => confirmSettingsDanger(
        context,
        title: l.updateDeviceTitle(device.name),
        description: l.updateDeviceHint,
        action: l.updateInstall,
      ),
      action: () async {
        await _api.requestDeviceUpdate(device.id);
        if (!mounted) return;
        TRToast.show(context, message: l.updateQueued, variant: TRStatusVariant.success);
      },
    );
  }

  Future<void> _revoke(SessionInfo s) async {
    if (s.current) return;
    final l = context.l10n;
    await _sessionCommand(
      s,
      confirm: () => confirmSettingsDanger(
        context,
        title: l.settingsRevokeTitle(s.name),
        action: l.settingsRevoke,
        description: l.settingsRevokeHint,
      ),
      action: () async {
        await _api.revokeSession(s.id);
        if (!mounted) return;
        setState(() => _sessions = _sessions?.where((item) => item.id != s.id).toList());
        TRToast.show(context, message: l.settingsSignedOutDevice(s.name), variant: TRStatusVariant.success);
      },
    );
  }

  int _generation = 0;
  Future<void> _loadAccounts() async {
    final generation = ++_generation;
    AccountInfo? verified;
    setState(() {
      _accountError = null;
      _me = null;
      _users = null;
    });
    await _guard(
      widget.session,
      (error) {
        if (mounted && generation == _generation) {
          setState(() {
            _accountError = error;
            _users = null;
            _me = verified;
          });
        }
      },
      () async {
        final me = await _api.me();
        if (!mounted || generation != _generation) return;
        setState(() {
          _me = verified = me;
          if (me.role != AccountRole.admin) _users = null;
        });
        if (me.role != AccountRole.admin) return;
        final users = await _api.users();
        if (mounted && generation == _generation) {
          setState(() => _users = users.where((user) => user.id != me.id).toList());
        }
      },
    );
  }

  void _editAccount([AccountInfo? account]) {
    context.go(Routes.detail(SettingsCategory.account, account?.id ?? 'new'));
  }

  bool _visible = true;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = ModalRoute.isCurrentOf(context) != false;
    if (visible && !_visible) _loadAccounts();
    _visible = visible;
  }

  TRNavigationRow _userRow(AppLocalizations l, AccountInfo user) {
    return TRNavigationRow(
      leading: const Icon(LucideIcons.userRound),
      label: Text(user.displayName.isEmpty ? user.email : user.displayName),
      description: Text(
        [
          if (user.displayName.isNotEmpty) user.email,
          roleLabel(l, user.role),
          statusLabel(l, user.status),
          if (user.hasPassword || user.hasOidc) _methods(l, user),
        ].join(' · '),
      ),
      onPressed: () => _editAccount(user),
    );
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
    final canCreate = _me?.role == AccountRole.admin && widget.session.status?.oidcOnly == false;
    return SettingsPage(
      pattern: Collection(create: canCreate ? CollectionCreate(l.accountCreate, _editAccount) : null),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.account),
      error: _sessionError ?? _onlineError ?? _accountError,
      retry: () {
        _load();
        _loadAccounts();
      },
      children: [
        for (final error in _actionErrors.values) SettingsErrorState(error.message, title: error.name),
        TRSettingsGroup(
          children: [
            if (_me case final me?)
              TRNavigationRow(
                leading: const Icon(LucideIcons.userRound),
                label: Text(l.accountProfile),
                description: Text([if (me.displayName.isNotEmpty) me.displayName, me.email].join(' · ')),
                onPressed: () => _editAccount(me),
              )
            else if (_accountError == null)
              const TRNavigationRow.staticContent(
                leading: Icon(LucideIcons.userRound),
                label: LoadingLine(.35),
                description: LoadingLine(.6),
              ),
            if (_me case final me? when me.hasPassword || me.hasOidc)
              TRNavigationRow.staticContent(
                leading: const Icon(LucideIcons.shieldCheck),
                label: Text(l.accountMethods),
                description: Text(_methods(l, me)),
              ),
            if (_canUsePassword(widget.session, _me))
              TRNavigationRow(
                leading: const Icon(LucideIcons.keyRound),
                label: Text(l.settingsChangePassword),
                onPressed: () => _changePassword(context),
              ),
            TRNavigationRow(
              leading: const Icon(LucideIcons.logOut),
              label: AppText.dangerAction(l.settingsSignOut),
              disclosure: false,
              onPressed: widget.session.signOut,
            ),
          ],
        ),

        if (_me?.role == AccountRole.admin && (_users?.isNotEmpty ?? (_accountError == null)))
          TRSettingsSection(
            title: l.accountUsers,
            child: TRSettingsGroup(
              children: [
                if (_users case final users?)
                  for (final user in users) _userRow(l, user)
                else if (_accountError == null)
                  const TRNavigationRow.staticContent(
                    leading: Icon(LucideIcons.userRound),
                    label: LoadingLine(.35),
                    description: LoadingLine(.6),
                  ),
              ],
            ),
          ),
        if (sessions != null || _sessionError == null)
          TRSettingsSection(
            title: l.settingsDevices,
            child: sessions == null
                ? const LoadingRegion(
                    child: LoadingRows(
                      settings: true,
                      leading: Icon(LucideIcons.monitor),
                      descriptionLines: 2,
                      trailing: loadingMenu,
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
    final locked = _loading || commandActive(s.id);
    final running = commandRunning(s.id);
    final onRevoke = locked ? null : () => _revoke(s);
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
              enabled: !locked,
              icon: running ? const TRSpinner(uiSize: TRVisualSize.sm) : const Icon(LucideIcons.ellipsis),
              menuChildren: [
                for (final d in targets)
                  TRMenuItem(
                    leadingIcon: const Icon(LucideIcons.download),
                    onPressed: locked ? null : () => _requestUpdate(s, d),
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
              appearance: AppAction.inlineRemoval,
              intent: AppAction.destructive,
              loading: running,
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

class _PasswordDialogState extends State<_PasswordDialog> with CommandLane, EditorSubmission {
  final _current = TextEditingController();
  final _next = TextEditingController();

  @override
  void dispose() {
    _current.dispose();
    _next.dispose();
    super.dispose();
  }

  @override
  Future<void> writeSubmission() => widget.api.changePassword(_current.text, _next.text);

  @override
  Widget build(BuildContext context) {
    return AppEditor(
      title: Text(context.l10n.settingsChangePassword),
      content: TRFlowColumn.fields(
        children: [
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
                controller: _next,
                obscureText: true,
                onEditingComplete: _next.clearComposing,
                onSubmitted: (_) => submit(),
              ),
            ],
          ),
          AppText.support(context.l10n.setupLength),
          if (submissionError case final message?) ErrorAlert(message),
        ],
      ),

      busy: submitting,
      fields: {_current: '', _next: ''},
      primaryAction: submitAction(context.l10n.settingsChange),
    );
  }
}

class AccountSettingsPage extends StatefulWidget {
  const AccountSettingsPage({required this.session, required this.id, this.leading, super.key});
  final AppSession session;
  final String id;
  final Widget? leading;

  @override
  State<AccountSettingsPage> createState() => _AccountSettingsPageState();
}

class _AccountSettingsPageState extends State<AccountSettingsPage> {
  AccountInfo? _target;
  bool _profile = false;
  bool _ready = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final session = widget.session;
    final id = widget.id;
    setState(() => _error = null);
    await _guard(
      session,
      (error) {
        if (mounted) setState(() => _error = error);
      },
      () async {
        final me = await session.api.me();
        if (!mounted) return;
        final profile = id == me.id;
        AccountInfo? target;
        if (profile) {
          target = me;
        } else if (me.role == AccountRole.admin && id != 'new') {
          target = (await session.api.users()).where((user) => user.id == id).firstOrNull;
        }
        if (!mounted) return;
        final create = id == 'new' && me.role == AccountRole.admin && session.status?.oidcOnly == false;
        if (!create && target == null) {
          context.go(Routes.settingsCategory(SettingsCategory.account));
          return;
        }
        setState(() {
          _profile = profile;
          _target = target;
          _ready = true;
        });
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_ready) {
      return AccountEditor(
        session: widget.session,
        leading: widget.leading,
        account: _target,
        profile: _profile,
        canReset: _canUsePassword(widget.session, _target) && _target?.status == AccountStatus.active,
        onSaved: () => context.go(Routes.settingsCategory(SettingsCategory.account)),
      );
    }
    return SettingsPage(
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.account),
      pattern: const Detail(),
      error: _error,
      retry: _load,
      children: [if (_error == null) const LoadingLine(.6)],
    );
  }
}
