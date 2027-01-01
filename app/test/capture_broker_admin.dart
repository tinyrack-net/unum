import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/connect/settings.dart';
import 'package:unum_app/src/l10n/localization.dart';

import 'capture_fonts.dart';
import 'settings_connect_test.dart' show AdminFixture, adminApp, providerSave;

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
        final f = AdminFixture()
          ..mobile = true
          ..remote = true;
        await t.pumpWidget(
          RepaintBoundary(
            key: key,
            child: adminApp(f, locale: const Locale('ko'), dark: dark),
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
            final file = File('../out/captures/provider/$state-$tag.png');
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
        await tap(l.connectProvider);
        await t.enterText(find.byType(TRTextField), 'https://relay.example.com');
        await t.pumpAndSettle();
        await snap('02-edit');
        await t.tap(providerSave(l));
        await t.pumpAndSettle();
        await snap('03-warning');
        await tap(l.connectProviderChange);
        expect(f.writes, hasLength(1));
        expect(f.remote || f.mobile, isFalse);
        expect(find.text(l.connectCustom), findsOneWidget);
        await snap('04-saved');
        await t.pumpWidget(const SizedBox.shrink());
      });
    }
  }
}
