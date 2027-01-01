import '../ui_policy.dart';
import '../action_roles.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../control_sizes.dart';
import '../l10n/localization.dart';
import '../pages/settings_page.dart';
import '../product_layout.dart';
import '../router.dart';
import '../session.dart';
import '../text_roles.dart';
import 'capsule_refresh.dart';
import 'demo_files.dart';
import 'demo_session.dart';
import 'controls.dart';
import 'options.dart';
import 'presets.dart';
import 'prompts.dart';
import 'requests.dart';

class Scenario {
  const Scenario(this.id, this.route, this.label, [this.stage = AppStage.ready, this.flags = const {}]);
  final Set<DemoFlag> flags;
  final String id, route;
  String get group => switch (id.split('.').first) {
    'chat' => 'chat',
    'env' => 'env',
    'auth' => 'auth',
    _ => 'settings',
  };
  final String Function(AppLocalizations) label;
  final AppStage stage;
  DemoSession create() => DemoSession(id, route, stage, flags);
  Scenario withFlags(Set<DemoFlag> flags) => Scenario(id, route, label, stage, Set.unmodifiable(flags));
  static Scenario? fromUri(Uri uri) {
    final s = find(uri.queryParameters['demo']);
    if (s == null) return null;
    final names = uri.queryParameters['flags']?.split(',') ?? [];
    final flags = availableFlags(s.id).where((f) => names.contains(f.name)).toSet();
    if (flags.contains(DemoFlag.single)) flags.remove(DemoFlag.many);
    if (flags.contains(DemoFlag.loading)) flags.remove(DemoFlag.error);
    return s.withFlags(flags);
  }

  static Scenario? find(String? id) => all.where((s) => s.id == id).firstOrNull;
  static final all = [
    Scenario('chat.approval', '/c/demo', (l) => l.statusWaiting),
    for (final kind in demoRequests.keys) Scenario('chat.request.$kind', '/c/demo', (l) => 'Request · $kind'),
    Scenario('chat.main', '/', (_) => 'Unum'),
    Scenario('chat.new', '/new', (l) => l.chatNewConversation),
    Scenario('chat.activity', '/c/demo', (l) => l.homeActivityDemo),
    Scenario('chat.markdown', '/c/demo', (_) => 'Markdown'),
    Scenario('chat.thinking', '/c/demo', (l) => l.chatThoughtProcess),
    Scenario('chat.long', '/c/demo', (l) => l.demoLong),
    Scenario('chat.browser', '/c/demo', (l) => l.browserLiveBrowserPage),
    Scenario('chat.streaming', '/c/demo', (l) => l.demoStream),
    Scenario('chat.waiting', '/c/demo', (l) => l.activityGettingStarted),
    Scenario('chat.goal', '/c/demo', (l) => l.chatGoal),
    Scenario('chat.queue', '/c/demo', (l) => l.chatQueue),
    Scenario('chat.running', '/c/demo', (l) => l.chatRunning),
    Scenario('chat.error', '/c/demo', (l) => l.demoError),
    Scenario('chat.attachments', '/c/demo', (l) => l.demoAttachments),
    Scenario('chat.html', '/c/demo', (_) => 'HTML'),
    Scenario('chat.history', '/c/demo', (_) => 'Paged history'),
    Scenario('chat.capsule', '/c/demo', (l) => l.settingsCapsules),
    Scenario('chat.tools', '/c/demo', (l) => l.demoTools),
    Scenario('chat.agents', '/c/demo', (l) => l.subagentTitle),
    Scenario('chat.work', '/c/demo', (l) => '${l.demoTools} · ${l.subagentTitle}'),
    Scenario('chat.work.running', '/c/demo', (l) => '${l.demoTools} · ${l.subagentTitle} · ${l.chatRunning}'),
    Scenario('chat.context', '/c/demo', (l) => l.chatContext),
    Scenario('chat.setup', '/c/demo', (l) => l.chatSetup),
    Scenario('chat.setup.custom', '/c/demo', (l) => '${l.chatSetup} · ${l.setupChosen}'),
    Scenario('settings.capsules', Routes.capsules, (l) => l.settingsCapsules),
    Scenario('settings.capsules.empty', Routes.capsules, (l) => '${l.settingsCapsules} · ${l.demoEmpty}'),
    Scenario('capsules.counter', Routes.capsule('counter-0'), (l) => '${l.settingsCapsules} · Counter'),
    for (final id in ['capsules.refresh.details', ...demoRefreshScenes])
      Scenario(
        id,
        Routes.capsule('sales'),
        (l) => '${l.settingsCapsules} · ${l.capsuleRefresh} · ${id.split('.').last}',
      ),
    Scenario('agents.edit', '/settings/agents/c06840cd-3515-4100-947d-633b039c7ba0', (l) => l.profileAgents),
    Scenario(
      'agents.preview',
      Routes.agentPreview('c06840cd-3515-4100-947d-633b039c7ba0'),
      (l) => l.agentPreviewTitle,
    ),
    Scenario('agents.own', '/settings/agents/writer', (l) => l.instructionsUseOwn),
    Scenario(
      'agents.permissions',
      '/settings/agents/c06840cd-3515-4100-947d-633b039c7ba0',
      (l) => '${l.profileAgents} · ${l.permTools}',
    ),
    Scenario('policy.capsules', '/settings/policy', (l) => l.capsulePermissionTitle),
    Scenario('policy.tools', '/settings/policy', (l) => l.permTools),
    Scenario('prompts', Routes.prompts, (l) => l.settingsPrompts),
    Scenario('prompts.system', Routes.systemPrompts, (l) => '${l.settingsPrompts} · ${l.promptSystem}'),
    Scenario(
      'prompts.compaction',
      Routes.promptGroup('compaction'),
      (l) => '${l.settingsPrompts} · ${l.promptReferenceGroup('compaction')}',
    ),
    for (final (name, id) in [
      ('base', 'base'),
      ('project', 'project'),
      ('skills', 'skills'),
      ('custom', demoCustomPrompt),
      ('new', 'new'),
    ])
      Scenario(
        'prompts.$name',
        Routes.systemPrompt(id),
        (l) => '${l.settingsPrompts} · ${name == 'new' ? l.promptAdd : l.promptBlockName(name)}',
      ),
    for (final (name, group, id) in [
      ('compaction.main', 'compaction', 'main'),
      ('resume', 'continuation', 'resume'),
      ('reports', 'background', 'reports'),
    ])
      Scenario(
        'prompts.$name',
        Routes.promptReference(group, id),
        (l) => '${l.settingsPrompts} · ${l.promptReferenceName('${group}_$id', id)}',
      ),
    Scenario('model.account', '/settings/model', (l) => l.accountProviderTitle),
    Scenario('model.account.retry', '/settings/model', (l) => '${l.accountProviderTitle} · ${l.modelFailed}'),
    Scenario('model.create', '/settings/model', (l) => l.providerAdd),
    for (final (id, label) in <(String, String Function(AppLocalizations))>[
      ('key', (l) => l.modelKey),
      ('local', (l) => l.providerKindLocal),
      ('custom', (l) => l.providerCustom),
      ('rejected', (l) => l.providerKeyRejected),
      ('unreachable', (l) => l.providerUnreachable),
      ('default', (l) => l.providerDefault),
      ('manual', (l) => l.providerNoList),
    ])
      Scenario('model.create.$id', '/settings/model', (l) => '${l.providerAdd} · ${label(l)}'),
    Scenario('model.edit', '/settings/model', (l) => l.providerEdit),
    for (final (id, label) in <(String, String Function(AppLocalizations))>[
      ('preset', (l) => l.modelKey),
      ('local', (l) => l.providerKindLocal),
      ('account', (l) => l.providerKindAccount),
      ('switch', (l) => l.providerSwitchCustom),
    ])
      Scenario('model.edit.$id', '/settings/model', (l) => '${l.providerEdit} · ${label(l)}'),
    Scenario('settings.model.no-default', '/settings/model', (l) => l.chatDefaultHint),
    Scenario('chat.no-default', '/', (l) => l.chatDefaultHint),
    Scenario('mcp.create', '/settings/mcp/new', (l) => l.mcpAddServer),
    Scenario('mcp.create.command', '/settings/mcp/new', (l) => '${l.mcpAddServer} · ${l.mcpCommand}'),
    Scenario('mcp.create.json', '/settings/mcp/new', (l) => '${l.mcpAddServer} · JSON'),
    Scenario('mcp.create.failed', '/settings/mcp/new', (l) => '${l.mcpAddServer} · ${l.mcpCouldNotConnect}'),
    Scenario('mcp.filter', '/settings/mcp', (l) => '${l.settingsMcp} · ${l.mcpFilterAttention}'),
    Scenario('mcp.permissions', '/settings/mcp/item-0', (l) => '${l.settingsMcp} · ${l.settingsPolicy}'),
    Scenario('mcp.detail', '/settings/mcp/item-1', (l) => '${l.settingsMcp} · ${l.mcpSignInNeeded}'),
    Scenario(
      'mcp.detail.local',
      '/settings/mcp/studio-1~filesystem',
      (l) => '${l.settingsMcp} · ${l.mcpCommand}',
    ),
    Scenario('mcp.detail.off', '/settings/mcp/studio-1~notes', (l) => '${l.settingsMcp} · ${l.mcpOff}'),
    Scenario('mcp.detail.error', '/settings/mcp/studio-1~github', (l) => '${l.settingsMcp} · ${l.mcpError}'),
    Scenario('browser.create', Routes.browserNew, (l) => l.browserNewProfile),
    Scenario('browser.work', Routes.browserProfile('work'), (l) => '${l.settingsBrowser} · 업무'),
    Scenario('browser.reset', Routes.browserProfile('personal'), (l) => l.browserResetAction),
    Scenario('vault.edit', '/settings/vault', (l) => '${l.settingsVault} · ${l.commonName}'),
    Scenario('vault.delete', '/settings/vault', (l) => '${l.settingsVault} · ${l.commonDelete}'),
    for (final entry in <String, String Function(AppLocalizations)>{
      'create': (l) => l.environmentsAdd,
      'edit': (l) => l.commonEdit,
      'delete': (l) => l.commonDelete,
      'default': (l) => l.commonDefault,
      'empty': (l) => l.demoEmpty,
      'offline': (l) => l.projectOffline,
      'hosts-error': (l) => '${l.settingsDevices} · ${l.demoError}',
      'many': (l) => l.demoMany,
      'loading': (l) => l.demoLoading,
      'error': (l) => l.demoError,
    }.entries)
      Scenario(
        'env.${entry.key}',
        Routes.settingsCategory(SettingsCategory.environments),
        (l) => '${l.settingsEnvironments} · ${entry.value(l)}',
      ),
    for (final id in viewerScenarios) Scenario(id, '/c/demo', (_) => id),
    Scenario('auth.connect', Routes.connect, (l) => l.authConnect, AppStage.connect),
    Scenario('auth.unreachable', Routes.connect, (l) => l.authConnectionFailed, AppStage.unreachable),
    Scenario('auth.setup', Routes.setup, (l) => l.setupWelcome, AppStage.setup),
    Scenario('auth.login', Routes.login, (l) => l.authSignIn, AppStage.login),
    Scenario('auth.loading', Routes.loading, (l) => l.demoLoading, AppStage.loading),
    Scenario('settings.search', Routes.settingsSearch, (l) => l.settingsSearch),
    Scenario('settings.notes.browse', Routes.notes, (l) => l.manageNotes),
    Scenario('settings.files.browse', Routes.files, (l) => l.manageFiles),
    Scenario('settings.scheduled-tasks.browse', Routes.schedules, (l) => l.schedulesTitle),
    Scenario(
      'settings.scheduled-tasks.detail',
      Routes.schedule('item-0'),
      (l) => '${l.schedulesTitle} · ${l.schedulesHistory}',
    ),
    Scenario(
      'settings.scheduled-tasks.edit',
      '${Routes.schedule('item-0')}/edit',
      (l) => '${l.schedulesTitle} · ${l.commonEdit}',
    ),
    Scenario(
      'settings.scheduled-tasks.duplicate',
      '${Routes.schedule('item-0')}/duplicate',
      (l) => '${l.schedulesTitle} · ${l.commonDuplicate}',
    ),
    Scenario('settings.archive.browse', Routes.viewer(SettingsCategory.archive), (l) => l.manageArchive),
    for (final category in SettingsCategory.destinations)
      if (category != SettingsCategory.environments)
        Scenario('settings.${category.slug}', Routes.settingsCategory(category), category.label),
    for (final category in [
      SettingsCategory.model,
      SettingsCategory.notes,
      SettingsCategory.vault,
      SettingsCategory.skills,
      SettingsCategory.mcp,
      SettingsCategory.scheduledTasks,
      SettingsCategory.files,
    ])
      Scenario(
        'settings.${category.slug}.empty',
        category == SettingsCategory.files ||
                category == SettingsCategory.notes ||
                category == SettingsCategory.scheduledTasks
            ? Routes.viewer(category)
            : Routes.settingsCategory(category),
        (l) => '${category.label(l)} · ${l.demoEmpty}',
      ),
  ];
}

class DemoPanel extends StatefulWidget {
  const DemoPanel({
    required this.scenario,
    required this.backend,
    required this.session,
    required this.select,
    required this.exit,
    required this.theme,
    required this.child,
    super.key,
  });
  final Scenario scenario;
  final DemoBackend backend;
  final DemoSession session;
  final ValueChanged<Scenario> select;
  final VoidCallback exit;
  final ValueChanged<ThemeMode> theme;
  final Widget child;
  @override
  State<DemoPanel> createState() => _DemoPanelState();
}

enum _View { browse, controls, save, saved }

class _DemoPanelState extends State<DemoPanel> with WidgetsBindingObserver {
  @override
  Future<bool> didPopRoute() async {
    if (!open) return false;
    if (view == _View.browse) {
      toggle();
    } else {
      show(view == _View.save ? _View.saved : _View.browse);
    }
    return true;
  }

  bool ready = false;
  bool open = false;
  bool hidden = false;
  late String group = widget.scenario.group;
  _View view = _View.browse;
  final search = TextEditingController();
  final name = TextEditingController();
  Map<String, Uri>? saved;
  bool busy = false, failed = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Do not let web focus traversal visit the router before its first layout.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => ready = true);
    });
    DemoPresets.load().then((value) {
      if (mounted) setState(() => saved = value);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    search.dispose();
    name.dispose();
    super.dispose();
  }

  void show(_View target) {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      view = target;
      failed = false;
      search.clear();
      name.clear();
    });
  }

  void toggle() {
    show(_View.browse);
    setState(() {
      open = !open;
      hidden = false;
      group = widget.scenario.group;
    });
  }

  void select(Scenario s) {
    FocusManager.instance.primaryFocus?.unfocus();
    widget.select(s);
  }

  void step(int delta) {
    final list = Scenario.all;
    select(list[(list.indexWhere((s) => s.id == widget.scenario.id) + delta) % list.length]);
  }

  Future<void> updateSaved(Map<String, Uri> next) async {
    if (busy) return;
    setState(() => busy = true);
    var ok = false;
    try {
      ok = await DemoPresets.save(next);
    } on PlatformException {
      ok = false;
    }
    if (!mounted) return;
    setState(() {
      busy = false;
      failed = !ok;
      if (ok) saved = next;
    });
    if (ok) show(_View.saved);
  }

  Widget browser(BuildContext context) {
    final l = context.l10n;
    final groups = {'chat': l.demoChat, 'env': l.demoEnv, 'settings': l.settingsTitle, 'auth': l.demoAuth};
    final q = search.text.trim().toLowerCase();
    final matches = Scenario.all.where(
      (s) =>
          q.isEmpty ? s.group == group : '${groups[s.group]} ${s.label(l)} ${s.id}'.toLowerCase().contains(q),
    );
    return TRFlowColumn.related(
      mainAxisSize: MainAxisSize.max,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        TRTextField(
          controller: search,
          placeholder: l.commonSearch,
          textInputAction: TextInputAction.search,
          onChanged: (_) => setState(() {}),
        ),
        if (q.isEmpty)
          SizedBox(
            width: double.infinity,
            child: Wrap(
              spacing: AppGap.of(context).toolbar,
              runSpacing: AppGap.of(context).toolbar,
              alignment: WrapAlignment.spaceBetween,
              children: [
                for (final e in groups.entries)
                  Semantics(
                    selected: e.key == group,
                    child: TRButton(
                      uiSize: UnumSize.secondary(context),
                      intent: AppAction.choice(e.key == group, navigation: true).intent,
                      appearance: AppAction.choice(e.key == group, navigation: true).appearance,
                      onPressed: () => setState(() => group = e.key),
                      child: Text(e.value),
                    ),
                  ),
              ],
            ),
          ),
        Expanded(
          child: ListView(
            key: ValueKey(q.isEmpty ? group : 'search'),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            children: [
              if (matches.isEmpty)
                TRText(l.demoNoResults)
              else
                TRNavigationGroup(
                  children: [
                    for (final s in matches)
                      TRNavigationRow(
                        label: Text(s.label(l)),
                        description: q.isEmpty ? null : Text(groups[s.group]!),
                        disclosure: false,
                        selected: s.id == widget.scenario.id,
                        trailing: s.id == widget.scenario.id ? const Icon(LucideIcons.check) : null,
                        onPressed: () => select(s),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget presets(BuildContext context) {
    final l = context.l10n;
    final key = name.text.trim();
    final taken = saved?.containsKey(key) ?? false;
    final entries = <String, Scenario>{
      for (final e in saved?.entries ?? const <MapEntry<String, Uri>>[]) e.key: ?Scenario.fromUri(e.value),
    };
    return ListView(
      children: [
        TRFlowColumn.group(
          mainAxisSize: MainAxisSize.max,
          children: [
            if (failed) TRText(l.commonSomethingWentWrong),
            if (view == _View.save) ...[
              TRTextField(
                controller: name,
                autofocus: true,
                label: l.demoPreset,
                errorText: taken ? l.demoNameTaken : null,
                onChanged: (_) => setState(() {}),
              ),
              TRButton(
                intent: AppAction.commit,
                onPressed: busy || key.isEmpty || taken || saved == null
                    ? null
                    : () => updateSaved({...saved!, key: Uri(queryParameters: widget.backend.parameters)}),
                child: Text(l.commonSave),
              ),
            ] else ...[
              TRButton(
                leading: const Icon(LucideIcons.bookmarkPlus),
                onPressed: () => show(_View.save),
                child: Text(l.demoSaveCurrent),
              ),
              if (entries.isEmpty)
                AppText.secondary(l.demoNoSaved)
              else
                TRNavigationGroup(
                  children: [
                    for (final e in entries.entries)
                      TRNavigationRow(
                        label: Text(e.key, maxLines: 2, overflow: TextOverflow.ellipsis),
                        description: Text(e.value.label(l)),
                        disclosure: false,
                        onPressed: () => select(e.value),
                        trailing: TRIconButton(
                          label: l.commonRemove,
                          icon: const Icon(LucideIcons.trash2),
                          onPressed: busy ? null : () => updateSaved({...saved!}..remove(e.key)),
                        ),
                      ),
                  ],
                ),
            ],
          ],
        ),
      ],
    );
  }

  Widget panel(BuildContext context) {
    final l = context.l10n;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final small = AppUiPolicy.of(context).useSheet;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final index = Scenario.all.indexWhere((s) => s.id == widget.scenario.id) + 1;
    final title = switch (view) {
      _View.browse => l.demoTitle,
      _View.controls => l.demoControls,
      _View.saved => l.demoSaved,
      _View.save => l.demoSaveCurrent,
    };
    return Align(
      alignment: small ? Alignment.bottomCenter : AlignmentDirectional.centerEnd,
      child: TRDrawer(
        placement: small ? TRDrawerPlacement.bottom : TRDrawerPlacement.end,
        scrollContent: false,
        dragBehavior: TRDrawerDragBehavior.handleOnly,
        onDismiss: toggle,
        content: LayoutBuilder(
          builder: (context, box) {
            // Preserve room for the search field and results when the keyboard opens.
            final compact = box.maxHeight < TRMeasurements.measureXl;
            return TRFlowColumn.related(
              mainAxisSize: MainAxisSize.max,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Row(
                  spacing: AppGap.of(context).toolbar,
                  children: [
                    if (view != _View.browse)
                      TRIconButton(
                        label: l.demoBack,
                        icon: const Icon(LucideIcons.arrowLeft),
                        onPressed: () => show(view == _View.save ? _View.saved : _View.browse),
                      ),
                    Expanded(child: AppText.paneTitle(title, maxLines: 1, overflow: TextOverflow.ellipsis)),
                    if (view == _View.browse)
                      TRIconButton(
                        label: l.demoSaved,
                        icon: const Icon(LucideIcons.bookmark),
                        onPressed: () => show(_View.saved),
                      ),
                    TRIconButton(label: l.windowClose, icon: const Icon(LucideIcons.x), onPressed: toggle),
                  ],
                ),
                if (!compact)
                  Row(
                    spacing: AppGap.of(context).toolbar,
                    children: [
                      TRIconButton(
                        label: l.demoPrevious,
                        icon: const Icon(LucideIcons.chevronLeft),
                        onPressed: () => step(-1),
                      ),
                      Expanded(
                        child: Text(
                          '$index/${Scenario.all.length} · ${widget.scenario.label(l)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                        ),
                      ),
                      TRIconButton(
                        label: l.demoNext,
                        icon: const Icon(LucideIcons.chevronRight),
                        onPressed: () => step(1),
                      ),
                    ],
                  ),
                if (!compact && view == _View.browse)
                  Row(
                    spacing: AppGap.of(context).inline,
                    children: [
                      Expanded(child: LanguagePicker(compact: true)),
                      TRIconButton(
                        label: l.demoDark,
                        icon: Icon(dark ? LucideIcons.sun : LucideIcons.moon),
                        onPressed: () => widget.theme(dark ? ThemeMode.light : ThemeMode.dark),
                      ),
                      TRIconButton(
                        label: l.instructionsReset,
                        icon: const Icon(LucideIcons.rotateCcw),
                        onPressed: () => step(0),
                      ),
                    ],
                  ),
                Expanded(
                  child: switch (view) {
                    _View.browse => browser(context),
                    _View.saved || _View.save => presets(context),
                    _View.controls => DemoControls(
                      backend: widget.backend,
                      apply: (flags) {
                        if (setEquals(flags, widget.scenario.flags)) {
                          toggle();
                        } else {
                          select(widget.scenario.withFlags(flags));
                        }
                      },
                      hide: () => setState(() {
                        open = false;
                        hidden = true;
                      }),
                    ),
                  },
                ),
                if (keyboard == 0)
                  SizedBox(
                    width: double.infinity,
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      runSpacing: AppGap.of(context).action,
                      children: [
                        TRButton(
                          appearance: AppAction.auxiliary,
                          onPressed: widget.exit,
                          child: Text(l.demoExit),
                        ),
                        if (view == _View.browse)
                          TRButton(onPressed: () => show(_View.controls), child: Text(l.demoControls)),
                      ],
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.keyD, control: true, shift: true): toggle,
      const SingleActivator(LogicalKeyboardKey.keyD, meta: true, shift: true): toggle,
      const SingleActivator(LogicalKeyboardKey.arrowLeft, alt: true): () => step(-1),
      const SingleActivator(LogicalKeyboardKey.arrowRight, alt: true): () => step(1),
      const SingleActivator(LogicalKeyboardKey.keyR, alt: true): () => step(0),
      if (open) const SingleActivator(LogicalKeyboardKey.escape): toggle,
    },
    child: Stack(
      fit: StackFit.expand,
      children: [
        ExcludeFocus(excluding: open || !ready, child: widget.child),
        if (open) ModalBarrier(color: context.tinyrackTheme.scrim, onDismiss: toggle),
        if (hidden)
          Align(
            alignment: Alignment.centerRight,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onLongPress: toggle,
              child: const SizedBox(width: ProductLayout.demoTriggerWidth, height: TRMeasurements.measureSm),
            ),
          ),
        if (ready && !hidden)
          SafeArea(
            child: open
                ? panel(context)
                : Padding(
                    padding:
                        MediaQuery.viewInsetsOf(context) +
                        const EdgeInsets.all(ProductLayout.demoLauncherInset),
                    child: LayoutBuilder(
                      builder: (context, box) {
                        final side = TRControlMetrics.heightOf(UnumSize.touch);
                        final pos = widget.session.launcher;
                        double move(double value, double delta, double extent) =>
                            extent <= side ? value : (value + 2 * delta / (extent - side)).clamp(-1.0, 1.0);
                        return Align(
                          alignment: pos,
                          child: GestureDetector(
                            onPanUpdate: (d) {
                              final current = widget.session.launcher;
                              setState(
                                () => widget.session.launcher = Alignment(
                                  move(current.x, d.delta.dx, box.maxWidth),
                                  move(current.y, d.delta.dy, box.maxHeight),
                                ),
                              );
                            },
                            child: TRSurface.overlay(
                              child: TRIconButton(
                                uiSize: UnumSize.touch,
                                intent: AppAction.commit,
                                label: context.l10n.demoTitle,
                                icon: const Icon(LucideIcons.panelsTopLeft),
                                onPressed: toggle,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
          ),
      ],
    ),
  );
}
