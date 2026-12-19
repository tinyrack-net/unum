import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_web_plugins/url_strategy.dart';
import 'package:marionette_flutter/marionette_flutter.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'src/l10n/localization.dart';
import 'src/device/desktop.dart';
import 'src/device/window_frame.dart';
import 'src/router.dart';
import 'src/session.dart';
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
  final locale = LocaleController(await SharedPreferences.getInstance());
  runApp(
    LocaleScope(
      notifier: locale,
      child: UnumApp(session: session..boot()),
    ),
  );
  // Started at sign-in: stay in the tray until opened.
  if (args.contains(LaunchAtLoginFeature.hiddenArg)) hideWindowAtStart();
}

class UnumApp extends StatefulWidget {
  const UnumApp({required this.session, super.key});

  final AppSession session;

  @override
  State<UnumApp> createState() => _UnumAppState();
}

class _UnumAppState extends State<UnumApp> {
  late final GoRouter _router = buildRouter(widget.session);
  final _updates = UpdateMonitor();

  @override
  void initState() {
    super.initState();
    _updates.start(
      () => _router.routerDelegate.navigatorKey.currentState?.overlay?.context,
      widget.session.device,
    );
  }

  @override
  void dispose() {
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
      theme: TinyrackTheme.light(),
      darkTheme: TinyrackTheme.dark(),
      routerConfig: _router,
      // One step above the design system's default: every field, select and
      // button is lg (40 px), so rows of mixed controls keep one height.
      builder: (context, child) {
        if (currentMessages.localeName != context.l10n.localeName) {
          currentMessages = context.l10n;
          for (final tray in widget.session.device.link.features.whereType<TrayFeature>()) {
            tray.refreshLanguage();
          }
        }
        // Routes paint their own surfaces through the system bars. Keep the
        // navigator full-screen so drawers and modal barriers cover them too.
        final dark = Theme.of(context).brightness == Brightness.dark;
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark).copyWith(
            statusBarColor: Colors.transparent,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarDividerColor: Colors.transparent,
            systemNavigationBarIconBrightness: dark ? Brightness.light : Brightness.dark,
          ),
          child: TRUiDensityScope(
            controlSize: TRUiSize.lg,
            child: DesktopFrame(child: child!),
          ),
        );
      },
    );
  }
}
