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
      'reset',
      'desktop',
    ]) {
      final theme = dark ? 'dark' : 'light';
      testWidgets('push review $state $theme', (t) async {
        SharedPreferences.setMockInitialValues({'alerts.enabled': true});
        final session = AppSession.demo()
          ..config = direct
          ..stage = AppStage.ready;
        final fixture = BrokerFixture(preferences: session.activity.preferences)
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
            expect(push.supported, isNotNull);
          }
          if (state == 'unconfirmed') {
            fixture.statusError = true;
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
        if (['enabled', 'denied', 'unknown', 'failed', 'reset'].contains(state)) {
          await t.tap(find.text(l.alertEnabled));
          for (var i = 0; i < 5; i++) {
            await t.pump();
            await t.runAsync(() async => Future<void>.delayed(Duration.zero));
          }
          await t.pumpAndSettle();
        }
        final message = switch (state) {
          'denied' => l.alertMobilePermission,
          'pending' => l.connectPushPending,
          'failed' => l.connectPushFailed,
          'unknown' || 'reset' => l.connectPushUnknown,
          'unconfirmed' => l.alertStatusFailed,
          _ => l.alertEnabled,
        };
        final hidden = state == 'unsupported' || state == 'blocked';
        expect(find.text(message), hidden ? findsNothing : findsOneWidget);
        expect(find.text(l.alertSettings), hidden ? findsNothing : findsOneWidget);
        expect(find.text(l.alertShowTitle), desktop ? findsOneWidget : findsNothing);
        if (!desktop) expect(push.supported, !hidden);
        final active = state == 'enabled';
        expect(push.enabled, active, reason: fixture.actions.join("-"));
        expect(
          push.registration.name,
          ['disabled', 'denied', 'unsupported', 'blocked', 'unconfirmed', 'desktop'].contains(state)
              ? 'inactive'
              : state == 'enabled'
              ? 'registered'
              : state == 'reset'
              ? 'unknown'
              : state,
        );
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
          final file = File('../out/captures/v156-alerts/push-$state-$theme.png');
          await file.parent.create(recursive: true);
          await file.writeAsBytes(bytes!.buffer.asUint8List());
        });
      });
    }
  }
}
