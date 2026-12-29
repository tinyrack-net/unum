import 'package:flutter/widgets.dart';
import 'package:unum_app/src/demo/options.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

import 'surface_audit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({'core.token': 'live', 'developer.server': 'live'}));
  for (final stress in [false, true]) {
    testWidgets('every registered scenario mounts without a live session (stress: $stress)', (tester) async {
      if (stress) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(320, 568);
        addTearDown(tester.view.reset);
      }
      final prefs = await SharedPreferences.getInstance();
      final live = AppSession();
      final locale = LocaleController(prefs);
      addTearDown(live.dispose);
      addTearDown(locale.dispose);
      final audit = SurfaceAudit();
      for (final base in Scenario.all) {
        final scenario = stress
            ? base.withFlags(
                availableFlags(base.id).intersection({
                  DemoFlag.many,
                  DemoFlag.longNames,
                  DemoFlag.files,
                  DemoFlag.tools,
                  DemoFlag.longChat,
                }),
              )
            : base;
        await tester.pumpWidget(
          DemoHost.preview(key: ValueKey(scenario.id), session: live, locale: locale, initial: scenario),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump(const Duration(milliseconds: 350));
        expect(tester.takeException(), isNull, reason: scenario.id);
        audit.inspect(scenario.id);
        final shell = scenario.stage == AppStage.unreachable ? RecoveryLayer : DemoPanel;
        expect(find.byType(shell), findsOneWidget, reason: scenario.id);
        expect(live.config, isNull);
      }
      audit.verify();
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
