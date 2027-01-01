import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_web_plugins/url_strategy.dart';
import 'package:marionette_flutter/marionette_flutter.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'src/density_preferences.dart';
import 'src/demo/demo_panel.dart';
import 'src/demo/demo_session.dart';
import 'src/l10n/localization.dart';
import 'src/device/desktop.dart';
import 'src/device/mac_menu.dart';
import 'src/device/window_frame.dart';
import 'src/device/window_menu.dart';
import 'src/device/mobile_preview.dart';
import 'src/connect/mobile_entry_stub.dart' if (dart.library.io) 'src/connect/mobile_entry_io.dart';
import 'src/router.dart';
import 'src/session.dart';
import 'src/widgets.dart' show AppDensity;
import 'src/device/updates.dart';

Future<void> main(List<String> args) async {
  // Debug builds can be driven by tools over the VM service (Marionette);
  // release builds never include the binding.
  if (kDebugMode && !kIsWeb) {
    // debugPrint also goes to the tool's log view.
    final logs = PrintLogCollector();
    MarionetteBinding.ensureInitialized(MarionetteConfiguration(logCollector: logs));
    final print = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.addLog(message);
      print(message, wrapWidth: wrapWidth);
    };
  } else {
    WidgetsFlutterBinding.ensureInitialized();
  }
  // Real paths (/settings/devices) instead of #/ fragments. The server
  // answers every unknown path with index.html.
  usePathUrlStrategy();
  final session = AppSession();
  SharedPreferences? prefs;
  late final LocaleController locale;
  try {
    prefs = await SharedPreferences.getInstance().timeout(const Duration(seconds: 3));
    locale = LocaleController(prefs);
  } catch (_) {
    // Render the recovery UI even when platform storage is unavailable.
    locale = LocaleController.preview(null);
  }
  runApp(DemoHost(session: session, locale: locale, prefs: prefs));
  // Started at sign-in: stay in the tray until opened.
  if (args.contains(LaunchAtLoginFeature.hiddenArg)) hideWindowAtStart();
}

class DemoHost extends StatefulWidget {
  const DemoHost({required this.session, required this.locale, this.prefs, super.key}) : initial = null;
  @visibleForTesting
  const DemoHost.preview({required this.session, required this.locale, required this.initial, super.key})
    : prefs = null;
  final SharedPreferences? prefs;
  final AppSession session;
  final LocaleController locale;
  final Scenario? initial;
  @override
  State<DemoHost> createState() => _DemoHostState();
}

class _DemoHostState extends State<DemoHost> {
  DemoSession? demo;
  Scenario? scenario;
  late final previewLocale = LocaleController.preview(widget.locale.value);
  ThemeMode theme = ThemeMode.system;
  bool booted = false;
  AppLifecycleListener? _macLifecycle;
  @override
  void initState() {
    super.initState();
    installSessionRestore(widget.session);
    widget.session.toggleDemo = enter;
    final device = widget.session.device;
    if (device.menu != null) {
      _macLifecycle = AppLifecycleListener(
        onResume: () {
          for (final login in device.link.features.whereType<MacLoginFeature>()) {
            device.link.refreshSystemSetting(login);
          }
        },
        onExitRequested: () async {
          await device.shutdown();
          return AppExitResponse.exit;
        },
      );
    }
    if (widget.initial case final initial?) {
      select(initial);
    } else {
      boot();
    }
  }

  void boot() {
    booted = true;
    widget.session.boot();
  }

  void enter() {
    final live = widget.session;
    if (demo != null || live.stage != AppStage.ready || !live.developer || live.config?.token == null) {
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    live.device.link.connectTo(null);
    live.device.computer?.signedOut();
    select(Scenario.all.first);
  }

  void select(Scenario? next) {
    final old = demo;
    setState(() {
      scenario = next;
      demo = next?.create();
      demo?.launcher = old?.launcher ?? Alignment.centerRight;
      demo?.toggleDemo = () => select(null);
      demo?.mobilePreview.value = old?.mobilePreview.value ?? widget.session.mobilePreview.value;
    });
    // The previous navigator still has listeners until the end of this frame.
    if (old != null) WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    if (next == null) {
      final live = widget.session;
      live.initialRoute = Routes.chat;
      if (!booted) {
        boot();
      } else if (live.stage == AppStage.ready) {
        live.device.link.connectTo(
          live.config,
          accountId: live.accountId,
          host: live.config?.local == true ? live.device.server : null,
        );
        live.device.computer?.signedIn(live.config!, accountId: live.accountId);
      }
    }
  }

  @override
  void dispose() {
    _macLifecycle?.dispose();
    demo?.dispose();
    previewLocale.dispose();
    widget.session.toggleDemo = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LocaleScope(
    notifier: demo == null ? widget.locale : previewLocale,
    child: UnumApp(
      key: ObjectKey(demo ?? widget.session),
      session: demo ?? widget.session,
      prefs: demo == null ? widget.prefs : null,
      scenario: scenario,
      select: select,
      theme: demo == null ? ThemeMode.system : theme,
      onTheme: (mode) => setState(() => theme = mode),
    ),
  );
}

class UnumApp extends StatefulWidget {
  const UnumApp({
    required this.session,
    this.select,
    this.prefs,
    this.scenario,
    this.theme = ThemeMode.system,
    this.onTheme,
    super.key,
  });
  final SharedPreferences? prefs;
  final Scenario? scenario;
  final ValueChanged<Scenario?>? select;
  final ThemeMode theme;
  final ValueChanged<ThemeMode>? onTheme;

  final AppSession session;

  @override
  State<UnumApp> createState() => _UnumAppState();
}

class _UnumAppState extends State<UnumApp> {
  late final GoRouter _router = buildRouter(widget.session, pairFlow: mobileEntry(widget.session));
  late final _density = DensityPreferences(widget.prefs);
  final _updates = UpdateMonitor();
  final _windowMenu = WindowMenuController();

  @override
  void initState() {
    super.initState();
    if (widget.session.isDemo) return;
    widget.session.device.menu?.openSettings = () {
      if (widget.session.stage == AppStage.ready) _router.go(Routes.settings);
    };
    widget.session.activity.open = (id) => _router.go(Routes.conversation(id));
    _updates.start(
      () => _router.routerDelegate.navigatorKey.currentState?.overlay?.context,
      widget.session.device,
      busy: () => widget.session.busyForUpdate,
    );
  }

  @override
  void dispose() {
    widget.session.device.menu?.openSettings = null;
    widget.session.activity.open = null;
    _density.dispose();
    _updates.dispose();
    _router.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(
      title: 'Unum',
      locale: context.dependOnInheritedWidgetOfExactType<LocaleScope>()?.notifier?.value,
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: appDelegates,
      debugShowCheckedModeBanner: false,
      themeMode: widget.theme,
      theme: TinyrackTheme.light(),
      darkTheme: TinyrackTheme.dark(),
      routerConfig: _router,
      builder: (context, child) {
        if (currentMessages.localeName != context.l10n.localeName) {
          currentMessages = context.l10n;
          widget.session.device.menu?.refresh();
          for (final tray in widget.session.device.link.features.whereType<TrayFeature>()) {
            tray.refreshLanguage();
          }
        }
        // Routes paint their own surfaces through the system bars. Keep the
        // navigator full-screen so drawers and modal barriers cover them too.
        final dark = Theme.of(context).brightness == Brightness.dark;
        final content = AnnotatedRegion<SystemUiOverlayStyle>(
          value: (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark).copyWith(
            statusBarColor: Colors.transparent,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarDividerColor: Colors.transparent,
            systemNavigationBarIconBrightness: dark ? Brightness.light : Brightness.dark,
          ),
          child: KeyboardBackGuard(
            child: AppDensity(
              child: DesktopFrame(
                child: MobilePreview(
                  enabled: widget.session.mobilePreview,
                  child: TRFeedbackRegion(
                    semanticLabel: context.l10n.toastNotifications,
                    child: widget.scenario == null || widget.session.stage == AppStage.unreachable
                        ? RecoveryLayer(
                            session: widget.session,
                            navigatorKey: _router.routerDelegate.navigatorKey,
                            child: child!,
                          )
                        : Overlay.wrap(
                            child: DemoPanel(
                              scenario: widget.scenario!,
                              session: widget.session as DemoSession,
                              backend: (widget.session as DemoSession).backend,
                              select: widget.select!,
                              exit: () => widget.select!(null),
                              theme: widget.onTheme!,
                              child: child!,
                            ),
                          ),
                  ),
                ),
              ),
            ),
          ),
        );
        final frame = DensityPreferencesScope(notifier: _density, child: content);
        if (!kIsWeb &&
            (defaultTargetPlatform == TargetPlatform.windows ||
                defaultTargetPlatform == TargetPlatform.linux)) {
          return WindowMenuScope(commands: _windowMenu, child: frame);
        }
        return frame;
      },
    );
  }
}
