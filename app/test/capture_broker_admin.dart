import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/connect/settings.dart';
import 'package:unum_app/src/l10n/localization.dart';

import 'capture_fonts.dart';
import 'settings_connect_test.dart' show AdminFixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  for (final mobile in [false, true]) {
    for (final dark in [false, true]) {
      final tag = '${mobile ? 'mobile' : 'desktop'}-${dark ? 'dark' : 'light'}';
      testWidgets(tag, (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 800);
        final key = GlobalKey();
        final f = AdminFixture();
        await t.pumpWidget(
          RepaintBoundary(
            key: key,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              locale: const Locale('ko'),
              supportedLocales: AppLocalizations.supportedLocales,
              localizationsDelegates: appDelegates,
              theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
              home: Scaffold(body: ConnectSettings(api: f.api)),
            ),
          ),
        );
        await t.pumpAndSettle();
        Future<void> snap(String state) async {
          expect(t.takeException(), isNull);

          final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          await t.runAsync(() async {
            final image = await boundary.toImage();
            final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
            image.dispose();
            final file = File('../out/captures/v156-admin/$state-$tag.png');
            await file.parent.create(recursive: true);
            await file.writeAsBytes(bytes!.buffer.asUint8List());
          });
        }

        final l = AppLocalizations.of(t.element(find.byType(ConnectSettings)));
        Future<void> tap(String text) async {
          await t.tap(find.text(text).last);
          await t.pumpAndSettle();
        }

        await snap('01-options');
        await t.tap(find.byType(TRSwitch).last);
        await t.pumpAndSettle();
        await snap('02-mobile-consent');
        await tap(l.connectAgree);
        expect(f.writes, hasLength(1));
        expect(f.remote, isFalse);
        expect(f.mobile, isTrue);
        await snap('03-mobile-only');
        await t.tap(find.byType(TRSwitch).first);
        await t.pumpAndSettle();
        await snap('04-remote-consent');
        await tap(l.connectAgree);
        expect(f.writes, hasLength(2));
        expect(f.remote && f.mobile, isTrue);
        await tap(l.linkLearn);
        await snap('05-details');
        await t.pumpWidget(const SizedBox.shrink());
      });
    }
  }
}
