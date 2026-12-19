import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import '../pages/settings_page.dart';
import '../router.dart';
import '../session.dart';
import 'demo_session.dart';
import 'controls.dart';
import 'options.dart';

class Scenario {
  const Scenario(this.id, this.route, this.label, [this.stage = AppStage.ready, this.flags = const {}]);
  final Set<DemoFlag> flags;
  final String id, route;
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
    Scenario('chat.new', '/', (l) => l.chatNewConversation),
    Scenario('chat.markdown', '/c/demo', (_) => 'Markdown'),
    Scenario('chat.long', '/c/demo', (l) => l.demoLong),
    Scenario('chat.streaming', '/c/demo', (l) => l.demoStream),
    Scenario('chat.error', '/c/demo', (l) => l.demoError),
    Scenario('chat.attachments', '/c/demo', (l) => l.demoAttachments),
    Scenario('chat.tools', '/c/demo', (l) => l.demoTools),
    Scenario('chat.agents', '/c/demo', (l) => l.settingsSubagents),
    Scenario('chat.context', '/c/demo', (l) => l.chatContext),
    Scenario('model.create', '/settings/model', (l) => l.providerAdd),
    Scenario('model.edit', '/settings/model', (l) => l.providerEdit),
    Scenario('mcp.create', '/settings/mcp', (l) => l.mcpAddServer),
    Scenario('vault.delete', '/settings/vault', (l) => '${l.settingsVault} · ${l.commonDelete}'),
    for (final entry in <String, String Function(AppLocalizations)>{
      'create': (l) => l.environmentsAdd,
      'edit': (l) => l.commonEdit,
      'delete': (l) => l.commonDelete,
      'default': (l) => l.commonDefault,
      'empty': (l) => l.demoEmpty,
      'offline': (l) => l.projectOffline,
      'many': (l) => l.demoMany,
      'loading': (l) => l.demoLoading,
      'error': (l) => l.demoError,
    }.entries)
      Scenario(
        'env.${entry.key}',
        Routes.settingsCategory(SettingsCategory.environments),
        (l) => '${l.settingsEnvironments} · ${entry.value(l)}',
      ),
    Scenario('auth.connect', Routes.connect, (l) => l.authConnect, AppStage.connect),
    Scenario('auth.unreachable', Routes.connect, (l) => l.authConnectionFailed, AppStage.unreachable),
    Scenario('auth.setup', Routes.setup, (l) => l.setupWelcome, AppStage.setup),
    Scenario('auth.login', Routes.login, (l) => l.authSignIn, AppStage.login),
    Scenario('auth.loading', Routes.loading, (l) => l.demoLoading, AppStage.loading),
    for (final category in SettingsCategory.values)
      if (category != SettingsCategory.environments)
        Scenario('settings.${category.slug}', Routes.settingsCategory(category), category.label),
    for (final category in [
      SettingsCategory.notes,
      SettingsCategory.vault,
      SettingsCategory.skills,
      SettingsCategory.mcp,
      SettingsCategory.scheduledTasks,
      SettingsCategory.files,
      SettingsCategory.capsules,
    ])
      Scenario(
        'settings.${category.slug}.empty',
        Routes.settingsCategory(category),
        (l) => '${category.label(l)} · ${l.demoEmpty}',
      ),
  ];
}

class DemoPanel extends StatefulWidget {
  const DemoPanel({
    required this.scenario,
    required this.backend,
    required this.select,
    required this.exit,
    required this.theme,
    required this.child,
    super.key,
  });
  final Scenario scenario;
  final DemoBackend backend;
  final ValueChanged<Scenario> select;
  final VoidCallback exit;
  final ValueChanged<ThemeMode> theme;
  final Widget child;
  @override
  State<DemoPanel> createState() => _DemoPanelState();
}

class _DemoPanelState extends State<DemoPanel> {
  // Flutter web can request the first focusable node before the router has
  // laid out its first route. Mount the floating control after that frame.
  bool ready = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => ready = true);
    });
  }

  bool open = false, controls = false;
  // The gallery must not tap outside an open popover to hide the controller.
  bool hidden = kIsWeb && Uri.base.queryParameters['capture'] == '1';
  String search = '';
  void toggle() => setState(() {
    open = !open;
    controls = false;
    hidden = false;
    search = '';
  });
  void step(int delta) {
    final list = Scenario.all;
    widget.select(list[(list.indexWhere((s) => s.id == widget.scenario.id) + delta) % list.length]);
  }

  Future<void> copy() async {
    final url = Uri.base.origin + Uri(path: '/', queryParameters: widget.backend.parameters).toString();
    await Clipboard.setData(ClipboardData(text: url));
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final matches = Scenario.all
        .where((s) => '${s.id} ${s.label(l)}'.toLowerCase().contains(search))
        .toList();
    final small = MediaQuery.sizeOf(context).width < 600;
    return CallbackShortcuts(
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
          if (open) ModalBarrier(color: Colors.black38, onDismiss: toggle),
          if (hidden)
            Align(
              alignment: Alignment.centerRight,
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onLongPress: toggle,
                child: const SizedBox(width: 24, height: 96),
              ),
            ),
          if (ready && !hidden)
            SafeArea(
              child: Align(
                alignment: open && small ? Alignment.bottomCenter : Alignment.centerRight,
                child: Material(
                  color: Theme.of(context).scaffoldBackgroundColor,
                  elevation: 6,
                  borderRadius: const BorderRadius.all(TRRadii.large),
                  child: open
                      ? SizedBox(
                          width: small ? double.infinity : 380,
                          height: small ? MediaQuery.sizeOf(context).height * .8 : double.infinity,
                          child: Padding(
                            padding: const EdgeInsets.all(TRSpacing.medium),
                            child: Column(
                              spacing: TRSpacing.small,
                              children: [
                                Row(
                                  children: [
                                    Expanded(child: TRText(l.demoTitle, variant: TRTextVariant.headingLg)),
                                    TRIconButton(
                                      label: l.windowClose,
                                      icon: const Icon(LucideIcons.x),
                                      onPressed: toggle,
                                    ),
                                  ],
                                ),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    TRIconButton(
                                      label: l.demoPrevious,
                                      icon: const Icon(LucideIcons.chevronLeft),
                                      onPressed: () => step(-1),
                                    ),
                                    TRIconButton(
                                      label: l.demoNext,
                                      icon: const Icon(LucideIcons.chevronRight),
                                      onPressed: () => step(1),
                                    ),
                                    TRIconButton(
                                      label: l.instructionsReset,
                                      icon: const Icon(LucideIcons.rotateCcw),
                                      onPressed: () => step(0),
                                    ),
                                    TRIconButton(
                                      label: l.demoDark,
                                      icon: Icon(dark ? LucideIcons.sun : LucideIcons.moon),
                                      onPressed: () => widget.theme(dark ? ThemeMode.light : ThemeMode.dark),
                                    ),
                                    if (kIsWeb)
                                      TRIconButton(
                                        label: l.demoCopy,
                                        icon: const Icon(LucideIcons.link),
                                        onPressed: copy,
                                      ),
                                  ],
                                ),
                                Row(
                                  children: [
                                    Expanded(child: LanguagePicker(compact: true)),
                                    TRButton(
                                      onPressed: () => setState(() {
                                        controls = !controls;
                                        search = '';
                                      }),
                                      child: Text(controls ? l.demoScenarios : l.demoControls),
                                    ),
                                  ],
                                ),
                                if (controls)
                                  Expanded(
                                    child: DemoControls(
                                      backend: widget.backend,
                                      apply: (flags) {
                                        if (setEquals(flags, widget.scenario.flags)) {
                                          toggle();
                                        } else {
                                          widget.select(widget.scenario.withFlags(flags));
                                        }
                                      },
                                      hide: () => setState(() {
                                        open = false;
                                        hidden = true;
                                      }),
                                    ),
                                  )
                                else ...[
                                  TRTextField(
                                    label: l.commonSearch,
                                    onChanged: (s) => setState(() => search = s.trim().toLowerCase()),
                                  ),
                                  Expanded(
                                    child: ListView(
                                      children: [
                                        if (matches.isNotEmpty)
                                          TRNavigationGroup(
                                            children: [
                                              for (final s in matches)
                                                TRNavigationRow(
                                                  label: Text(s.label(l)),
                                                  description: Text(s.id),
                                                  disclosure: false,
                                                  trailing: s.id == widget.scenario.id
                                                      ? const Icon(LucideIcons.check)
                                                      : null,
                                                  onPressed: () => widget.select(s),
                                                ),
                                            ],
                                          ),
                                      ],
                                    ),
                                  ),
                                ],
                                TRButton(onPressed: widget.exit, child: Text(l.demoExit)),
                              ],
                            ),
                          ),
                        )
                      : TRIconButton(
                          label: l.demoTitle,
                          icon: const Icon(LucideIcons.panelsTopLeft),
                          onPressed: toggle,
                        ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
