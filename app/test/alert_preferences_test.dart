import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/notifications/preferences.dart';
import 'package:unum_app/src/notifications/settings_section.dart';
import 'package:unum_app/src/widgets.dart';

import 'connect_mobile_push_test.dart' show BrokerFixture;

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('only desktop platforms without permission prompts default to enabled', () async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    for (final platform in TargetPlatform.values) {
      debugDefaultTargetPlatformOverride = platform;
      final prefs = AlertPreferences();
      await prefs.load();
      expect(prefs.enabled, !kIsWeb && [TargetPlatform.linux, TargetPlatform.windows].contains(platform));
      expect([prefs.completed, prefs.waiting, prefs.failed, prefs.showTitle], everyElement(isTrue));
      expect(prefs.minimumSeconds, 10);
      prefs.dispose();
    }
  });

  test('notification choices persist independently of the master switch', () async {
    SharedPreferences.setMockInitialValues({'alerts.minimumSeconds': 999});
    final prefs = AlertPreferences();
    await prefs.load();
    expect(prefs.minimumSeconds, 10);
    expect(AlertPreferences.minimumOptions, [0, 5, 10, 30, 60]);
    await prefs.setEnabled(true);
    await prefs.setCompleted(false);
    await prefs.setWaiting(false);
    await prefs.setFailed(false);
    await prefs.setShowTitle(false);
    await prefs.setMinimumSeconds(0);
    await prefs.setEnabled(false);
    prefs.dispose();
    final restored = AlertPreferences();
    await restored.load();
    expect(restored.enabled, isFalse);
    expect([
      restored.completed,
      restored.waiting,
      restored.failed,
      restored.showTitle,
    ], everyElement(isFalse));
    expect(restored.minimumSeconds, 0);
    restored.dispose();
  });

  testWidgets('first status failure keeps the section and retries only the read', (tester) async {
    final fixture = BrokerFixture()..statusCode = 404;
    addTearDown(fixture.dispose);
    await tester.runAsync(fixture.push.start);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: AppDensity(
            child: AlertSettingsSection(
              preferences: fixture.prefs,
              push: fixture.push,
              requestPermission: () async => fail('Unexpected permission prompt'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final l = tester.element(find.byType(AlertSettingsSection)).l10n;
    expect(find.text(l.alertSettings), findsOneWidget);
    expect(find.text(l.alertStatusFailed), findsOneWidget);
    expect(find.text(l.alertEnabled), findsNothing);
    fixture.statusCode = 200;
    await tester.tap(find.text(l.commonTryAgain));
    for (var i = 0; i < 5; i++) {
      await tester.pump();
      await tester.runAsync(() async => Future<void>.delayed(Duration.zero));
    }
    await tester.pumpAndSettle();
    expect(find.text(l.alertStatusFailed), findsNothing);
    expect(find.text(l.commonTryAgain), findsNothing);
    expect(find.text(l.alertEnabled), findsOneWidget);
    expect(fixture.actions, ['brokerAvailable', 'GET', 'brokerAvailable', 'GET']);
  });

  for (final width in [390.0, 1280.0]) {
    testWidgets('notifications require explicit permission and preserve choices at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 844);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final prefs = AlertPreferences();
      addTearDown(prefs.dispose);
      await prefs.setEnabled(false);
      var requests = 0;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: AppDensity(
              child: SingleChildScrollView(
                child: AlertSettingsSection(
                  preferences: prefs,
                  requestPermission: () async => ++requests > 1,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final l = tester.element(find.byType(AlertSettingsSection)).l10n;
      Future<void> tap(String label) async {
        await tester.tap(find.text(label).last);
        await tester.pumpAndSettle();
      }

      expect(requests, 0);
      expect(find.text(l.alertShowTitle), findsNothing);
      await tap(l.alertEnabled);
      expect(find.text(l.alertPermission), findsOneWidget);
      expect(prefs.enabled, isFalse);
      await tap(l.alertEnabled);
      expect(find.text(l.alertPermission), findsNothing);
      expect(prefs.enabled, isTrue);
      await tap(l.alertShowTitle);
      expect(prefs.showTitle, isFalse);
      await tap(l.activitySeconds('10'));
      await tap(l.activitySeconds('30'));
      expect(prefs.minimumSeconds, 30);
      await tap(l.alertEnabled);
      expect(requests, 2);
      expect(prefs.enabled, isFalse);
      expect(prefs.showTitle, isFalse);
    });
  }
}
