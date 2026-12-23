import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/device/features.dart';
import 'package:unum_app/src/device/update_release.dart';
import 'package:unum_app/src/device/updates.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  testWidgets('manual check joins automatic request and reports its result', (tester) async {
    final device = DeviceFeatures.create(quit: () async {});
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: TRFeedbackRegion(
          semanticLabel: 'Notifications',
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
    await tester.pumpAndSettle();
    expect(requests, 1);
    expect(find.text('No updates available.'), findsOneWidget);
    expect(find.text('Check for updates'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(find.text('No updates available.'), findsNothing);
    await check(false);
    await tester.pumpAndSettle();
    expect(find.text('No updates available.'), findsNothing);
    await runUpdateCheck(context, device, manual: true, detect: () async => throw Exception());
    await tester.pumpAndSettle();
    expect(find.text(context.l10n.updateFailed), findsOneWidget);
    expect(find.text(context.l10n.routerRetry), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
