import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/device/features.dart';
import 'package:unum_app/src/device/update_release.dart';
import 'package:unum_app/src/device/updates.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('automatic installation defaults off and persists explicit changes', () async {
    SharedPreferences.setMockInitialValues({});
    await loadAutomaticUpdates();
    expect(automaticUpdates.value, false);
    await setAutomaticUpdates(true);
    await loadAutomaticUpdates();
    expect(automaticUpdates.value, true);
    await setAutomaticUpdates(false);
    await loadAutomaticUpdates();
    expect(automaticUpdates.value, false);
  });
  for (final scenario in ['remote', 'cancel', 'untrusted', 'android']) {
    testWidgets('unattended: $scenario', (tester) async {
      automaticUpdates.value = false;
      final device = DeviceFeatures.inert();
      await tester.pumpWidget(const SizedBox());
      final context = tester.element(find.byType(SizedBox));
      final steps = <String>[];
      var idle = false;
      var allowed = true;
      Future<void> run() => runUpdateCheck(
        context,
        device,
        manual: false,
        unattended: true,
        idle: () => idle,
        allowed: () => allowed,
        detect: () async => scenario == 'android' ? UpdateTarget.android : UpdateTarget.appImage,
        lookup: (_) async => UpdateRelease('2.0.0', Uri.parse('https://example.org/fixture'), 1, 'x'),
        authenticate: (_) async {
          steps.add('verify');
          if (scenario == 'untrusted') throw const FormatException();
        },
        fetch: (_, _, _) async {
          steps.add('fetch');
          return File('fixture');
        },
        apply: (_, _, _) async {
          steps.add('apply');
        },
      );
      final pending = run();
      await tester.pump();
      if (scenario == 'remote' || scenario == 'cancel') {
        expect(steps, ['verify', 'fetch']);
        await run();
        idle = true;
        allowed = scenario != 'cancel';
        await tester.pump(const Duration(seconds: 5));
      }
      await pending;
      expect(steps, switch (scenario) {
        'android' => <String>[],
        'untrusted' => ['verify'],
        'cancel' => ['verify', 'fetch'],
        _ => ['verify', 'fetch', 'apply'],
      });
    });
  }
}
