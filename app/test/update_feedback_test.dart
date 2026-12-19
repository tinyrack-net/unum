import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/device/features.dart';
import 'package:unum_app/src/device/update_release.dart';
import 'package:unum_app/src/device/updates.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/widgets.dart';

void main() {
  testWidgets('manual check joins automatic request and reports its result', (tester) async {
    final device = DeviceFeatures.create(quit: () async {});
    final controller = TRToastController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: AppToasts(
          controller: controller,
          child: Scaffold(body: UpdateRow(device: device)),
        ),
      ),
    );
    final context = tester.element(find.byType(UpdateRow));
    final result = Completer<UpdateRelease?>();
    int requests = 0;
    Future<void> check(bool manual) => runUpdateCheck(
      context,
      device,
      manual: manual,
      detect: () async => UpdateTarget.appImage,
      lookup: (_) {
        requests++;
        return result.future;
      },
    );
    final pending = check(false);
    await tester.pump();
    expect(find.text('Checking for updates…'), findsOneWidget);
    await check(true);
    result.complete(null);
    await pending;
    await tester.pump();
    expect(requests, 1);
    expect((controller.toasts.single.title as Text).data, 'Unum is up to date.');
    expect(find.text('Check for updates'), findsOneWidget);
    controller.dismissAll();
    await check(false);
    expect(controller.toasts, isEmpty);
    await runUpdateCheck(context, device, manual: true, detect: () async => throw Exception());
    expect(controller.toasts.single.variant, TRStatusVariant.danger);
    expect(controller.toasts.single.action, isNotNull);
    controller.dismissAll();
  });
}
