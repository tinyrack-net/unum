import 'package:flutter/widgets.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';

// Separate entry point: no live session, preferences, sign-in or demo controls.
Widget scene(String name) {
  final scenario = Scenario.find(name);
  if (scenario == null) {
    throw ArgumentError('Unknown scene: $name. Try ${Scenario.all.map((s) => s.id).join(', ')}');
  }
  return LocaleScope(
    notifier: LocaleController.preview(Locale(Uri.base.queryParameters['lang'] ?? 'en')),
    child: UnumApp(session: scenario.create()),
  );
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(scene(Uri.base.queryParameters['scene']!));
}
