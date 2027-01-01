import '../command_lane.dart';
import '../action_roles.dart';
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
import '../connect/settings.dart';
import '../connect/login_invite.dart';
import 'session_detail.dart';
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
import 'general_page.dart';
import 'data_page.dart';
import 'developer_page.dart';
import 'about_page.dart';
import 'mcp_page.dart';
import 'policy_page.dart';
import 'provider_dialog.dart';
import 'provider_flow.dart';
import 'provider_form.dart';
import 'capsules_page.dart';
import 'account_editor.dart';
import 'resources_page.dart';
import 'notes_page.dart';
import 'schedules_page.dart';
import 'skills_page.dart';
import 'this_device_page.dart';
import 'browser_page.dart';
import 'vault_page.dart';

enum _SettingsGroup {
  experience,
  agents,
  connections,
  automation,
  identity,
  admin,
  app;

  String label(AppLocalizations l) => switch (this) {
    experience => l.settingsExperience,
    agents => l.profileAgents,
    connections => l.settingsConnections,
    automation => l.settingsAutomation,
    admin => l.settingsServerAdmin,
    identity => l.settingsIdentity,
    app => l.settingsApp,
  };
}

enum SettingsCategory {
  general(_SettingsGroup.experience, LucideIcons.settings),
  chat(_SettingsGroup.experience, LucideIcons.messageSquare),
  model(_SettingsGroup.agents, LucideIcons.sparkles),
  agents(_SettingsGroup.agents, LucideIcons.bot),
  instructions(_SettingsGroup.agents, LucideIcons.scrollText),
  skills(_SettingsGroup.agents, LucideIcons.bookOpenText),
  environments(_SettingsGroup.connections, LucideIcons.server),
  mcp(_SettingsGroup.connections, LucideIcons.plug),
  browser(_SettingsGroup.connections, LucideIcons.globe),
  thisDevice(_SettingsGroup.connections, LucideIcons.smartphone),
  notes(_SettingsGroup.automation, LucideIcons.notebook),
  scheduledTasks(_SettingsGroup.automation, LucideIcons.calendarClock),
  files(_SettingsGroup.automation, LucideIcons.folder),
  archive(_SettingsGroup.automation, LucideIcons.archive),
  capsules(_SettingsGroup.automation, LucideIcons.blocks),
  account(_SettingsGroup.identity, LucideIcons.userRound),
  policy(_SettingsGroup.identity, LucideIcons.shieldCheck),
  vault(_SettingsGroup.identity, LucideIcons.lockKeyhole),
  users(_SettingsGroup.admin, LucideIcons.users),
  connect(_SettingsGroup.admin, LucideIcons.globe),
  resources(_SettingsGroup.admin, LucideIcons.cpu),
  about(_SettingsGroup.app, LucideIcons.info),
  developer(_SettingsGroup.app, LucideIcons.code);

  SettingsCategory? get parent => switch (this) {
    instructions => agents,
    _ => null,
  };

  // Capsules retain their heading metadata, but live in the main library.
  static final destinations = values.where((c) => c != capsules);

  const SettingsCategory(this._group, this.icon);
  final _SettingsGroup _group;
  final IconData icon;
  String label(AppLocalizations l) => switch (this) {
    SettingsCategory.instructions => l.instructionsGlobal,
    SettingsCategory.general => l.settingsGeneral,
    SettingsCategory.users => l.accountUsers,
    SettingsCategory.resources => l.resourcesTitle,
    SettingsCategory.agents => l.settingsAgents,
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
    SettingsCategory.connect => l.settingsConnect,
    SettingsCategory.thisDevice => l.settingsThisDevice,
    SettingsCategory.policy => l.settingsPolicy,
    SettingsCategory.account => l.settingsAccount,
    SettingsCategory.about => l.settingsAbout,
  };

  // Keep category descriptions for search only.
  String description(AppLocalizations l) => switch (this) {
    SettingsCategory.general => l.settingsGeneralDescription,
    SettingsCategory.users => l.settingsUsersDescription,
    SettingsCategory.resources => l.resourcesSummary,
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
    SettingsCategory.connect => l.settingsConnectDescription,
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
        selected: location == Routes.settings
            ? SettingsCategory.destinations.first
            : selected?.parent ?? selected,
      ),
      contentPane: child,
    );
  }
}

class _SettingsIndex extends StatefulWidget {
  const _SettingsIndex({required this.session, this.selected});
  final AppSession session;
  final SettingsCategory? selected;
  @override
  State<_SettingsIndex> createState() => _SettingsIndexState();
}

class _SettingsIndexState extends State<_SettingsIndex> {
  late final _account = Future<AccountInfo>.sync(widget.session.api.me);

  @override
  void initState() {
    super.initState();
    widget.session.queries.warmSettings();
  }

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
      body: FutureBuilder<AccountInfo>(
        future: _account,
        builder: (context, snapshot) => SettingsCategoryList(
          session: widget.session,
          account: snapshot.data,
          compact: TRAdaptiveLayoutScope.of(context).widthClass == TRAdaptiveWidthClass.compact,
          selected: widget.selected,
        ),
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
  bool matches(SettingsCategory c, AppLocalizations l) => _results(c, l).isNotEmpty;

  Iterable<({String title, String? section, String? target})> _results(
    SettingsCategory c,
    AppLocalizations l,
  ) sync* {
    if (c == SettingsCategory.capsules) return;
    if (c._group == _SettingsGroup.admin && account?.role != AccountRole.admin) return;
    if (c == SettingsCategory.connect && session.isConnect) return;
    if (c == SettingsCategory.developer && !session.developer) return;
    final term = query?.trim().toLowerCase() ?? '';
    if (term.isEmpty) {
      if (c.parent == null) yield (title: c.label(l), section: null, target: null);
      return;
    }
    // Index localized UI strings only, never user data or credentials.
    String normalize(String value) => value.toLowerCase().replaceAll(RegExp(r'\s+'), '');
    final needle = normalize(term);
    bool hit(String value) => normalize(value).contains(needle);
    final options = switch (c) {
      SettingsCategory.general => {
        'language': (
          null,
          [
            l.settingsLanguage,
            l.settingsDensity,
            l.settingsDensityAuto,
            l.settingsDensityStandard,
            l.settingsDensityComfortable,
          ],
        ),
        if (session.mobileNotifications
            ? session.linkNotifications.value?.supported == true
            : session.activity.alerts.supported)
          'alerts': (l.alertSettings, [l.alertEnabled, if (!session.mobileNotifications) l.alertShowTitle]),
      },
      SettingsCategory.chat => {
        'display': (l.settingsChatDisplay, [l.chatPageTurns, l.chatGroupTools]),
        'sending': (l.settingsChatSending, [l.chatDefaultSend, l.chatSteerHandling, l.chatQueueHandling]),
      },
      SettingsCategory.files => {
        'retention': (null, [l.filesRetention]),
      },
      SettingsCategory.archive => {
        'retention': (null, [l.archiveRetention]),
      },
      SettingsCategory.thisDevice => {
        'address': (null, [l.authAddress]),
        'computer': (null, [l.thisUseThisComputer]),
      },
      SettingsCategory.model => {
        'providers': (null, [l.providerList]),
        'default': (null, [l.providerDefault]),
      },
      SettingsCategory.about => {
        'version': (null, [l.appVersionLabel]),
      },
      SettingsCategory.notes => {
        'access': (null, [l.notesAccess]),
      },
      SettingsCategory.scheduledTasks => {
        'tasks': (null, [l.schedulesEnable, l.schedulesAccess]),
      },
      SettingsCategory.account => {
        'profile': (
          null,
          [
            l.accountProfile,
            l.authEmail,
            l.accountMethods,
            if (_canUsePassword(session, account)) l.settingsChangePassword,
            l.settingsSignOut,
          ],
        ),
        'devices': (null, [l.settingsDevices]),
      },
      _ => const <String, (String?, List<String>)>{},
    };
    var found = false;
    for (final entry in options.entries) {
      final (section, labels) = entry.value;
      final hits = labels.where(hit);
      if (hits.isEmpty && section != null && hit(section)) {
        yield (title: section, section: null, target: entry.key);
        found = true;
      }
      for (final title in hits) {
        yield (title: title, section: section, target: entry.key);
        found = true;
      }
    }
    if (found && !hit(c.label(l))) return;
    final keywords = switch (c) {
      SettingsCategory.account => [if (account?.hasOidc == true) 'OIDC'],
      SettingsCategory.users => [if (session.status?.oidcOnly == false) l.accountCreate],
      SettingsCategory.connect => [
        l.connectAdminRemote,
        l.connectAdminMobile,
        l.connectProvider,
        l.connectRemote,
      ],
      SettingsCategory.resources => [
        l.resourcesHeap,
        l.resourcesWorkers,
        l.resourcesDataCalls,
        l.resourcesToolCalls,
        l.resourcesRecent,
      ],
      SettingsCategory.thisDevice => [l.mcpLocalLink],
      SettingsCategory.general || SettingsCategory.files || SettingsCategory.about => <String>[],
      SettingsCategory.model => [l.modelKey, l.modelProvider],
      SettingsCategory.archive => [l.manageArchive],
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
    if ([
      c.label(l),
      if (c.parent == null) c._group.label(l),
      if (c != SettingsCategory.general ||
          !session.mobileNotifications ||
          session.linkNotifications.value?.supported == true)
        c.description(l),
      ...keywords,
    ].any(hit)) {
      yield (title: c.label(l), section: null, target: null);
    }
  }

  final SettingsCategory? selected;
  final bool compact;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([session, if (session.mobileNotifications) session.linkNotifications]),
    builder: (context, _) => ListenableBuilder(
      listenable: session.mobileNotifications ? session.linkNotifications.value ?? session : session,
      builder: (context, _) {
        final l = context.l10n;
        final searching = query?.trim().isNotEmpty == true;
        final groups = <Widget>[];
        for (final group in _SettingsGroup.values) {
          final rows = <TRNavigationRow>[
            for (final c in SettingsCategory.destinations.where((c) => c._group == group))
              for (final result in _results(c, l))
                TRNavigationRow(
                  leading: Icon(c.icon),
                  label: Text(result.title),
                  description: !searching
                      ? null
                      : Text(
                          [
                            if (c.parent case final parent?) parent.label(l),
                            if (result.target != null) c.label(l),
                            ?result.section,
                            if (result.target == null && c.parent == null) c.description(l),
                          ].join(' › '),
                        ),
                  disclosure: compact,
                  selected: c == selected,
                  onPressed: () => context.go(
                    Uri(
                      path: query == null ? Routes.settingsEntry(c) : '${Routes.settingsSearch}/${c.slug}',
                      fragment: result.target,
                    ).toString(),
                  ),
                ),
          ];
          if (rows.isEmpty) continue;
          groups.add(
            TRSettingsSection(
              title: group.label(l),
              child: TRSettingsGroup(children: rows),
            ),
          );
        }
        if (query != null) {
          return TRFlowColumn.pageGroups(
            children: [...groups, if (groups.isEmpty) AppText.secondary(l.settingsNoMatch)],
          );
        }
        return TRNavigationPane(topInset: TRFloatingPane.topInsetOf(context), children: groups);
      },
    ),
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
  const SettingsCategoryPage({required this.session, required this.category, this.linked = false, super.key});
  final bool linked;

  final AppSession session;
  final SettingsCategory category;

  @override
  Widget build(BuildContext context) {
    final leading = linked || category.parent != null
        ? const SettingsUp()
        : TRAdaptiveLayoutScope.of(context).widthClass == TRAdaptiveWidthClass.compact
        ? SettingsUp(label: context.l10n.settingsBackToSettings)
        : null;
    return switch (category) {
      SettingsCategory.general => GeneralSettings(session: session, leading: leading),
      SettingsCategory.users => UserManagementSettings(session: session, leading: leading),
      SettingsCategory.resources => ResourceSettings(session: session, leading: leading),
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
      SettingsCategory.files || SettingsCategory.archive => DataSettings(
        key: ValueKey(category),
        session: session,
        category: category,
        leading: leading,
      ),
      SettingsCategory.scheduledTasks => SchedulesPage(session: session, leading: leading),
      SettingsCategory.notes => NotesPage(session: session, leading: leading),
      SettingsCategory.skills => SkillsSettings(session: session, leading: leading),
      SettingsCategory.mcp => McpSettings(session: session, leading: leading),
      SettingsCategory.browser => BrowserSettings(session: session, leading: leading),
      SettingsCategory.vault => VaultSettings(session: session, leading: leading),
      SettingsCategory.policy => PolicySettings(session: session, leading: leading),
      SettingsCategory.connect => ConnectSettings(
        key: ObjectKey(session.api),
        api: session.api,
        leading: leading,
      ),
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
    _load(initial: true);
  }

  Future<void> _load({bool initial = false}) => runRead(() async {
    final connections = await widget.session.queries.fetch(
      Queries.providers,
      staleTime: initial ? widget.session.queries.settingsFreshness : Duration.zero,
    );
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
        Routes.child(context, Uri.encodeComponent(id)),
        extra: (catalog: _connections!, custom: custom, onOpen: onOpen),
      );

  Future<void> _add([void Function(ConnectionFlow)? onOpen]) async {
    final previous = _connections!;
    // GoRouter.push leaves the category URL unchanged but creates a Page,
    // which overlayHistory ignores. A compact root route lets browser Back
    // reach the flow's PopScope before leaving the category.
    final compact =
        TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width) == TRAdaptiveWidthClass.compact;
    final result = compact
        ? await Navigator.of(context, rootNavigator: true).push<LlmProviders>(
            MaterialPageRoute(
              builder: (_) => TRSurface.page(
                child: SafeArea(
                  child: AddConnectionPage(
                    session: widget.session,
                    catalog: previous,
                    leading: const SettingsUp(),
                    onOpen: onOpen,
                  ),
                ),
              ),
            ),
          )
        : await _open('new', onOpen: onOpen);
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
      key: SettingsTarget.anchor(context, 'providers'),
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
          KeyedSubtree(key: SettingsTarget.anchor(context, 'default'), child: _defaultModel(connections)),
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
  bool _canInvite = false, _inviting = false;
  String? _accountError;
  List<SessionInfo>? _sessions;
  String? _sessionError;
  String? _onlineError;
  final _actionErrors = <String, ({String name, String message})>{};

  @override
  void initState() {
    super.initState();
    _loadProfile();
    _sessions = widget.session.queries.peek(Queries.sessions);
    _showDevices(widget.session.queries.peek(Queries.devices) ?? []);
    if (widget.session.isConnect) return;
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

  Future<bool> _revoke(SessionInfo s, {BuildContext? detailContext}) async {
    if (s.current) return false;
    bool revoked = false;
    final l = context.l10n;
    await _sessionCommand(
      s,
      confirm: () => confirmSettingsDanger(
        detailContext ?? context,
        title: l.settingsRevokeTitle(s.name),
        action: l.settingsRevoke,
        description: l.settingsRevokeHint,
      ),
      action: () async {
        await _api.revokeSession(s.id);
        revoked = true;
        if (!mounted) return;
        setState(() => _sessions = _sessions?.where((item) => item.id != s.id).toList());
        TRToast.show(context, message: l.settingsSignedOutDevice(s.name), variant: TRStatusVariant.success);
      },
    );
    return revoked;
  }

  int _generation = 0;
  Future<void> _loadProfile() async {
    final generation = ++_generation;
    setState(() {
      _accountError = null;
      _me = null;
      _canInvite = false;
    });
    await _guard(
      widget.session,
      (error) {
        if (mounted && generation == _generation) setState(() => _accountError = error);
      },
      () async {
        final me = await _api.me();
        if (mounted && generation == _generation) setState(() => _me = me);
        if (!mounted ||
            generation != _generation ||
            widget.session.isConnect ||
            me.status != AccountStatus.active) {
          return;
        }
        try {
          final caps = await _api.connectCapabilities();
          if (mounted && generation == _generation && identical(_me, me)) {
            setState(() => _canInvite = caps.remote);
          }
        } catch (_) {
          // A legacy or offline server must not prevent ordinary account management.
        }
      },
    );
  }

  bool _visible = true;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = ModalRoute.isCurrentOf(context) != false;
    if (visible && !_visible) _loadProfile();
    _visible = visible;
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
      pattern: const Preferences(),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.account),
      error: _sessionError ?? _onlineError ?? _accountError,
      retry: () {
        _load();
        _loadProfile();
      },
      children: [
        for (final error in _actionErrors.values) SettingsErrorState(error.message, title: error.name),
        TRSettingsGroup(
          key: SettingsTarget.anchor(context, 'profile'),
          children: [
            if (_me case final me?)
              TRNavigationRow(
                leading: const Icon(LucideIcons.userRound),
                label: Text(l.accountProfile),
                description: Text([if (me.displayName.isNotEmpty) me.displayName, me.email].join(' · ')),
                onPressed: () => Routes.openChild(context, Uri.encodeComponent(me.id)),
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

        if (!widget.session.isConnect && (sessions != null || _sessionError == null))
          TRSettingsSection(
            key: SettingsTarget.anchor(context, 'devices'),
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
                      if (_me case final me? when _canInvite)
                        TRNavigationRow(
                          leading: const Icon(LucideIcons.qrCode),
                          label: Text(l.linkDevice),
                          onPressed: _inviting
                              ? null
                              : () async {
                                  setState(() => _inviting = true);
                                  try {
                                    await showLoginInvite(context, _api, me);
                                  } finally {
                                    if (mounted) {
                                      setState(() => _inviting = false);
                                      await _load();
                                    }
                                  }
                                },
                        ),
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
    Future<void> openDetail() async {
      if (commandActive(s.id) || _loading) return;
      final renamed = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (detailContext) => SessionDetail(
            session: widget.session,
            device: s,
            revoke: () => _revoke(s, detailContext: detailContext),
          ),
        ),
      );
      if (mounted && renamed == true) await _load();
    }

    return TRNavigationRow(
      key: ValueKey('session-${s.id}'),
      leading: Icon(_deviceIcon(s.name)),
      label: Text(s.current ? '${s.name} · ${l.settingsThisDevice}' : s.name),
      description: Text(lines.where((line) => line.isNotEmpty).join('\n')),
      disclosure: s.current && targets.isEmpty,
      onPressed: locked ? null : openDetail,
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
  if (n.contains('galaxy') ||
      n.contains('pixel') ||
      n.contains('android') ||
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

class UserManagementSettings extends StatefulWidget {
  const UserManagementSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<UserManagementSettings> createState() => _UserManagementSettingsState();
}

class _UserManagementSettingsState extends State<UserManagementSettings> {
  List<AccountInfo>? _users;
  String? _error;
  int _generation = 0;
  bool _visible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = ModalRoute.isCurrentOf(context) != false;
    if (_visible == visible) return;
    _visible = visible;
    if (visible) {
      _load();
    } else {
      _generation++;
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    final session = widget.session;
    setState(() {
      _users = null;
      _error = null;
    });
    await _guard(
      session,
      (error) {
        if (mounted && generation == _generation) setState(() => _error = error);
      },
      () async {
        final me = await session.api.me();
        if (!mounted || generation != _generation) return;
        if (me.role != AccountRole.admin) {
          context.go(Routes.settingsCategory(SettingsCategory.account));
          return;
        }
        final users = await session.api.users();
        if (mounted && generation == _generation) {
          setState(() => _users = users.where((user) => user.id != me.id).toList());
        }
      },
    );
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
      onPressed: () => Routes.openChild(context, Uri.encodeComponent(user.id)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final users = _users;
    final create = users != null && widget.session.status?.oidcOnly == false
        ? CollectionCreate(l.accountCreate, () => Routes.openChild(context, 'new'))
        : null;
    return SettingsPage(
      pattern: Collection(create: create),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.users),
      error: _error,
      retry: _load,
      children: [
        if (users == null && _error == null)
          const TRSettingsGroup(
            children: [
              TRNavigationRow.staticContent(
                leading: Icon(LucideIcons.userRound),
                label: LoadingLine(.35),
                description: LoadingLine(.6),
              ),
            ],
          )
        else if (users != null && users.isEmpty)
          create?.empty() ?? SettingsEmptyState(l.agentPreviewEmpty)
        else if (users != null)
          TRSettingsGroup(children: [for (final user in users) _userRow(l, user)]),
      ],
    );
  }
}

class AccountSettingsPage extends StatefulWidget {
  const AccountSettingsPage({
    required this.session,
    required this.id,
    this.management = false,
    this.leading,
    super.key,
  });
  final AppSession session;
  final String id;
  final bool management;
  final Widget? leading;

  @override
  State<AccountSettingsPage> createState() => _AccountSettingsPageState();
}

class _AccountSettingsPageState extends State<AccountSettingsPage> {
  int _generation = 0;
  AccountInfo? _target;
  bool _profile = false;
  bool _ready = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(AccountSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.id != widget.id ||
        oldWidget.management != widget.management ||
        oldWidget.session != widget.session) {
      _load();
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    final session = widget.session;
    final id = widget.id;
    setState(() {
      _error = null;
      _ready = false;
      _target = null;
    });
    await _guard(
      session,
      (error) {
        if (mounted && generation == _generation) setState(() => _error = error);
      },
      () async {
        final me = await session.api.me();
        if (!mounted || generation != _generation) return;
        final profile = id == me.id;
        AccountInfo? target;
        if (widget.management && (profile || me.role != AccountRole.admin)) {
          context.go(Routes.settingsCategory(SettingsCategory.account));
          return;
        }
        if (profile) {
          target = me;
        } else if (me.role == AccountRole.admin && id != 'new') {
          target = (await session.api.users()).where((user) => user.id == id).firstOrNull;
        }
        if (!mounted || generation != _generation) return;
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
        onSaved: () => context.pop(),
      );
    }
    return SettingsPage(
      leading: widget.leading,
      heading: SettingsHeading.category(
        widget.management ? SettingsCategory.users : SettingsCategory.account,
      ),
      pattern: const Detail(),
      error: _error,
      retry: _load,
      children: [if (_error == null) const LoadingLine(.6)],
    );
  }
}
