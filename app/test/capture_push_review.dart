import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:unum_app/src/pages/general_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/notifications/settings_section.dart';

import 'capture_fonts.dart';

import 'connect_mobile_push_test.dart' show BrokerFixture, direct, channel;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  for (final dark in [false, true]) {
    for (final state in [
      'disabled',
      'denied',
      'pending',
      'enabled',
      'failed',
      'unknown',
      'unsupported',
      'blocked',
      'unconfirmed',
      'initial-error',
      'retry-success',
      'admin',
      'server-unsupported',
      'reset',
      'desktop',
    ]) {
      final theme = dark ? 'dark' : 'light';
      testWidgets('push review $state $theme', (t) async {
        SharedPreferences.setMockInitialValues({'alerts.enabled': true});
        final session = AppSession.demo()
          ..config = direct
          ..stage = AppStage.ready;
        final initialError = state == 'initial-error' || state == 'retry-success';
        final fixture = BrokerFixture(preferences: session.activity.preferences)
          ..statusCode = initialError ? 404 : 200
          ..reason = switch (state) {
            'admin' => 'disabled_by_admin',
            'server-unsupported' => 'unsupported',
            _ => null,
          }
          ..available = state != 'blocked'
          ..supported = state != 'unsupported'
          ..permission = state != 'denied'
          ..pending = state == 'pending'
          ..prepare = state != 'failed'
          ..uncertain = state == 'unknown' || state == 'reset';
        final push = fixture.push;
        final desktop = state == 'desktop';
        if (!desktop) session.linkNotifications.value = push;
        final locale = LocaleController.preview(const Locale('ko'));
        addTearDown(() {
          session.linkNotifications.value = null;
          fixture.messenger.setMockMethodCallHandler(channel, null);
          push.dispose();
          session.dispose();
          locale.dispose();
        });
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = desktop ? const Size(1280, 900) : const Size(390, 844);
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        final key = GlobalKey();
        Future<void> render() async {
          if (desktop) {
            await t.runAsync(session.activity.preferences.load);
          } else {
            await t.runAsync(push.start);
          }
          if (state == 'unconfirmed') {
            fixture.statusCode = 503;
            await t.runAsync(push.refresh);
          }
          await t.pumpWidget(
            RepaintBoundary(
              key: key,
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                locale: const Locale('ko'),
                supportedLocales: AppLocalizations.supportedLocales,
                localizationsDelegates: appDelegates,
                theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
                home: LocaleScope(
                  notifier: locale,
                  child: Scaffold(body: GeneralSettings(session: session)),
                ),
              ),
            ),
          );
          await t.pumpAndSettle();
        }

        await render();
        final context = t.element(find.byType(AlertSettingsSection));
        final l = context.l10n;
        expect(Localizations.localeOf(context).languageCode, 'ko');
        expect(Theme.of(context).brightness, dark ? Brightness.dark : Brightness.light);
        expect(push.enabled, isFalse);
        Future<void> tap(String label) async {
          await t.tap(find.text(label));
          for (var i = 0; i < 5; i++) {
            await t.pump();
            await t.runAsync(() async => Future<void>.delayed(Duration.zero));
          }
          await t.pumpAndSettle();
        }

        if (initialError) {
          expect(find.text(l.alertStatusFailed), findsOneWidget);
          expect(find.text(l.commonTryAgain), findsOneWidget);
          expect(find.text(l.alertEnabled), findsNothing);
          if (state == 'retry-success') {
            fixture.statusCode = 200;
            await tap(l.commonTryAgain);
            expect(find.text(l.alertStatusFailed), findsNothing);
            expect(find.text(l.commonTryAgain), findsNothing);
            expect(fixture.actions, ['brokerAvailable', 'GET', 'brokerAvailable', 'GET']);
            expect(push.canEnable, isTrue);
          }
        }
        if (['enabled', 'denied', 'unknown', 'failed', 'reset'].contains(state)) {
          await tap(l.alertEnabled);
        }
        final message = switch (state) {
          'denied' => l.alertMobilePermission,
          'pending' => l.connectPushPending,
          'failed' => l.connectPushFailed,
          'unknown' || 'reset' => l.connectPushUnknown,
          'unconfirmed' || 'initial-error' => l.alertStatusFailed,
          'unsupported' => l.alertLocalUnsupported,
          'blocked' || 'server-unsupported' => l.alertServerUnsupported,
          'admin' => l.alertDisabledByAdmin,
          _ => l.alertEnabled,
        };
        expect(find.text(message), findsOneWidget);
        expect(find.text(l.alertSettings), findsOneWidget);
        expect(find.text(l.alertShowTitle), desktop ? findsOneWidget : findsNothing);
        if (!desktop && !push.supported) expect(find.text(l.alertEnabled), findsNothing);
        final active = state == 'enabled';
        expect(push.enabled, active, reason: fixture.actions.join("-"));
        expect(push.registration.name, switch (state) {
          'enabled' => 'registered',
          'reset' || 'unknown' => 'unknown',
          'pending' || 'failed' => state,
          _ => 'inactive',
        });
        expect(find.text(l.alertWaiting), active || desktop ? findsOneWidget : findsNothing);
        if (state == 'reset') {
          await t.tap(find.text(l.linkResetPush));
          await t.pumpAndSettle();
          expect(find.text(l.alertResetDescription), findsOneWidget);
          expect(fixture.actions, isNot(contains('DELETE')));
        }
        expect(session.config!.token, direct.token);
        expect(session.config!.baseUrl, direct.baseUrl);
        expect(session.stage, AppStage.ready);
        expect(t.takeException(), isNull);
        final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await t.runAsync(() async {
          final image = await boundary.toImage();
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          image.dispose();
          final file = File('../out/captures/connect-alerts/push-$state-$theme.png');
          await file.parent.create(recursive: true);
          await file.writeAsBytes(bytes!.buffer.asUint8List());
        });
      });
    }
  }
}
