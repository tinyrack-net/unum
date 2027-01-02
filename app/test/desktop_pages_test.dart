import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/pages/this_device_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/connect_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    if (!Platform.environment.containsKey('UNUM_SCREENSHOTS')) return;
    final manifest = jsonDecode(await rootBundle.loadString('FontManifest.json')) as List;
    for (final family in manifest) {
      final loader = FontLoader(family['family']);
      for (final font in family['fonts']) {
        loader.addFont(rootBundle.load(font['asset']));
      }
      await loader.load();
    }
  });
  for (final width in [390.0, 1280.0]) {
    for (final dark in [false, true]) {
      testWidgets('direct server entry at $width, dark=$dark', (t) async {
        await t.binding.setSurfaceSize(Size(width, 800));
        addTearDown(() => t.binding.setSurfaceSize(null));
        final key = GlobalKey();
        Future<void> capture(String name) async {
          final out = Platform.environment['UNUM_SCREENSHOTS'];
          if (out != null) {
            final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
            await t.runAsync(() async {
              final frame = await boundary.toImage();
              final bytes = await frame.toByteData(format: ui.ImageByteFormat.png);
              final size = width < 600 ? 'mobile' : 'desktop';
              final scheme = dark ? 'dark' : 'light';
              await File('$out/$name-$size-$scheme.png').writeAsBytes(bytes!.buffer.asUint8List());
              frame.dispose();
            });
          }
        }

        Future<void> render(Widget child, String name) async {
          await t.pumpWidget(
            RepaintBoundary(
              key: key,
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                localizationsDelegates: appDelegates,
                theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
                home: child,
              ),
            ),
          );
          await t.pumpAndSettle();
          await capture(name);
        }

        String? connected;
        await render(
          ConnectPage(
            onConnect: (url, _) async {
              connected = url;
            },
          ),
          'connect',
        );
        final input = find.byType(EditableText);
        expect(input, findsOneWidget);
        await t.enterText(input, 'unum.example.test');
        await t.pumpAndSettle();
        final l = t.element(input).l10n;
        await t.tap(find.widgetWithText(TRButton, l.authConnect));
        await t.pumpAndSettle();
        expect(connected, 'https://unum.example.test');
        final session = AppSession()..config = CoreConfig(baseUrl: connected!);
        addTearDown(session.dispose);
        session.device.computer?.discoverForTest = () async => const [];
        await render(Scaffold(body: ThisDeviceSettings(session: session)), 'this-device');
        expect(find.text(connected!), findsOneWidget);
        if (session.device.computer != null) {
          expect(find.text(l.thisUseThisComputer), findsWidgets);
          expect(session.device.computer!.enabled, isFalse);
        }
      }, variant: TargetPlatformVariant.only(width < 600 ? TargetPlatform.android : TargetPlatform.windows));
    }
  }
}
