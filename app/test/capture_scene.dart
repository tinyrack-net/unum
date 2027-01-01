import 'package:flutter/widgets.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/demo/options.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';

// Separate entry point: no live session, preferences, sign-in or demo controls.
Widget scene(String name) {
  final scenario = captureScenario(name);
  if (scenario == null) {
    throw ArgumentError('Unknown scene: $name. Try ${Scenario.all.map((s) => s.id).join(', ')}');
  }
  return LocaleScope(
    notifier: LocaleController.preview(Locale(Uri.base.queryParameters['lang'] ?? 'en')),
    child: UnumApp(session: scenario.create()),
  );
}

// Keep explicit scenes (including env.loading) authoritative. Never silently
// capture the ready state when a demo does not support a requested flag.
Scenario? captureScenario(String name) {
  if (name == 'capsules.tool') {
    return Scenario(name, Routes.capsule('Dashboard 1'), (l) => l.settingsCapsules);
  }
  final exact = Scenario.find(name);
  if (exact != null) return exact;
  final split = name.lastIndexOf('.');
  if (split < 1) return null;
  final base = Scenario.find(name.substring(0, split));
  if (base == null) return null;
  for (final flag in [DemoFlag.loading, DemoFlag.error]) {
    if (name.substring(split + 1) == flag.name && availableFlags(base.id).contains(flag)) {
      return base.withFlags({flag});
    }
  }
  return null;
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(scene(Uri.base.queryParameters['scene']!));
}
