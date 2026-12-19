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

class Scenario {
  const Scenario(this.id, this.route, this.label, [this.stage = AppStage.ready]);
  final String id, route;
  final String Function(AppLocalizations) label;
  final AppStage stage;
  DemoSession create() => DemoSession(id, route, stage);
  static Scenario? find(String? id) => all.where((s) => s.id == id).firstOrNull;
  static final all = [
    Scenario('chat.approval', '/c/demo', (l) => l.statusWaiting),
    Scenario('chat.new', '/', (l) => l.chatNewConversation),
    Scenario('chat.markdown', '/c/demo', (_) => 'Markdown'),
    Scenario('chat.long', '/c/demo', (l) => l.demoLong),
    Scenario('chat.streaming', '/c/demo', (l) => l.demoStream),
    Scenario('chat.error', '/c/demo', (l) => l.demoError),
    for (final entry in <String, String Function(AppLocalizations)>{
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
  ];
}

class DemoPanel extends StatefulWidget {
  const DemoPanel({
    required this.scenario,
    required this.select,
    required this.exit,
    required this.theme,
    required this.child,
    super.key,
  });
  final Scenario scenario;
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

  bool open = false;
  String search = '';
  void toggle() => setState(() {
    open = !open;
    search = '';
  });
  void step(int delta) {
    final list = Scenario.all;
    widget.select(list[(list.indexOf(widget.scenario) + delta) % list.length]);
  }

  Future<void> copy() async {
    final url = Uri.base.origin + Uri(path: '/', queryParameters: {'demo': widget.scenario.id}).toString();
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
          if (ready)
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
                                const LanguagePicker(),
                                TRTextField(
                                  label: l.commonSearch,
                                  onChanged: (s) => setState(() => search = s.trim().toLowerCase()),
                                ),
                                Expanded(
                                  child: ListView(
                                    children: [
                                      TRNavigationGroup(
                                        children: [
                                          for (final s in matches)
                                            TRNavigationRow(
                                              label: Text(s.label(l)),
                                              description: Text(s.id),
                                              disclosure: false,
                                              trailing: s == widget.scenario
                                                  ? const Icon(LucideIcons.check)
                                                  : null,
                                              onPressed: () => widget.select(s),
                                            ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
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
