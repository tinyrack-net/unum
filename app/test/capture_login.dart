import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/connect/qr.dart';
import 'package:unum_app/src/connect/qr_scanner.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/connect_page.dart';

import 'capture_fonts.dart';
import 'login_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  for (final mobile in [true, false]) {
    for (final dark in [false, true]) {
      final tag = '${mobile ? 'mobile' : 'desktop'}-${dark ? 'dark' : 'light'}';
      testWidgets('login ko $tag', (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 800);
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        final key = GlobalKey();
        final f = LoginFixture();
        final locale = LocaleController.preview(const Locale('ko'));
        addTearDown(locale.dispose);
        Future<void> show(Widget home) async {
          await t.pumpWidget(
            RepaintBoundary(
              key: key,
              child: LocaleScope(
                notifier: locale,
                child: MaterialApp(
                  key: UniqueKey(),
                  debugShowCheckedModeBanner: false,
                  locale: locale.value,
                  supportedLocales: AppLocalizations.supportedLocales,
                  localizationsDelegates: appDelegates,
                  theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
                  home: home,
                ),
              ),
            ),
          );
          await t.pumpAndSettle();
        }

        Future<void> snap(String stage) async {
          expect(t.takeException(), isNull);
          for (final value in [f.invite.secret, f.invite.inviteId, 'unum://']) {
            expect(find.textContaining(value, skipOffstage: false), findsNothing);
          }
          final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          final saved = await t.runAsync(() async {
            final image = await boundary.toImage();
            final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
            image.dispose();
            final file = File('../out/captures/v157-login/$stage-$tag.png');
            await file.parent.create(recursive: true);
            await file.writeAsBytes(bytes!.buffer.asUint8List());
            return true;
          });
          expect(saved, isTrue);
        }

        await show(f.home);
        final l = await f.open(t);
        expect(find.byType(ConnectInviteQr), findsOneWidget);
        await snap('01-qr');
        await f.claim(t);
        expect(find.text(l.linkAllow).hitTestable(), findsOneWidget);
        await snap('02-approval');
        await t.tap(find.text(l.linkAllow));
        await t.pumpAndSettle();
        expect(find.text(l.connectApproved), findsOneWidget);
        await snap('03-approved');
        if (mobile) {
          final done = Completer<void>();
          await show(
            ConnectPage(
              onConnect: (_, _) async => fail('unexpected server'),
              onPair: (_, _, claim) {
                claim(f.fingerprint);
                return (done: done.future, cancel: () => done.complete());
              },
            ),
          );
          expect(find.text(l.pairScan), findsOneWidget);

          // Inject only a parsed, synthetic QR result. No camera, network or clipboard.
          t.widget<ConnectQrScanner>(find.byType(ConnectQrScanner)).onInvite(f.invite);
          await t.pumpAndSettle();
          expect(find.text(l.pairConfirm), findsOneWidget);
          await t.tap(find.text(l.pairConfirm));
          await t.pumpAndSettle();
          expect(find.text(l.loginWaitHint), findsOneWidget);
          expect(find.textContaining(RegExp(r'\b[0-9]{3} [0-9]{3}\b')), findsNothing);
          expect(find.textContaining(f.invite.relayUrl!.origin).hitTestable(), findsNothing);
          await snap('06-waiting');
        }
        await t.pumpWidget(const SizedBox.shrink());
      });
    }
  }
}
