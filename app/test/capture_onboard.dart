import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/setup_page.dart';

import 'capture_fonts.dart';
import 'support/connections.dart' show press;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  for (final dark in [false, true]) {
    for (final size in [const Size(390, 844), const Size(1280, 800)]) {
      final scene = '${size.width.toInt()}x${size.height.toInt()}-${dark ? 'dark' : 'light'}';
      testWidgets('onboarding $scene', (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = size;
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        final demo = Scenario.find('auth.setup')!.create();
        addTearDown(demo.dispose);
        final key = GlobalKey();
        await t.pumpWidget(
          RepaintBoundary(
            key: key,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              locale: const Locale('ko'),
              supportedLocales: AppLocalizations.supportedLocales,
              localizationsDelegates: appDelegates,
              theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
              home: SetupPage(
                config: demo.config!,
                status: ServerStatus.fromJson({
                  'name': 'Unum',
                  'version': 'test',
                  'configured': false,
                  'auth': {'mode': 'password'},
                  'setup_connect_origin': 'https://connect.unum.tinyrack.net',
                  'setup_mobile_supported': true,
                  'protocol_version': appProtocolVersion,
                  'llm_defaults': {'base_url': '', 'model': '', 'has_key': false, 'presets': []},
                }),
                onDone: (_) => fail('unexpected setup'),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        final context = t.element(find.byType(SetupPage));
        final l = context.l10n;
        expect(Localizations.localeOf(context).languageCode, 'ko');
        expect(Theme.of(context).brightness, dark ? Brightness.dark : Brightness.light);
        final inputs = find.byType(EditableText);
        await t.enterText(inputs.first, 'test');
        await press(t, l.commonContinue);
        await t.enterText(inputs.first, 'test@example.test');
        for (final input in [inputs.at(1), inputs.last]) {
          await t.enterText(input, 'test-only');
        }
        await press(t, l.commonContinue);
        await press(t, l.setupLater);
        Future<void> capture(String state) async {
          expect(t.takeException(), isNull);
          expect(t.widgetList<TRSwitch>(find.byType(TRSwitch)).map((s) => s.checked), [
            state != 'off',
            state != 'off',
          ]);
          final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          await t.runAsync(() async {
            final image = await boundary.toImage();
            final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
            image.dispose();
            final file = File('../out/captures/onboard-final/$scene-$state.png');
            await file.parent.create(recursive: true);
            await file.writeAsBytes(bytes!.buffer.asUint8List());
          });
        }

        await capture('initial');
        await press(t, l.connectAdminRemote);
        await press(t, l.setupMobile);
        await capture('off');
        await press(t, l.connectAdminRemote);
        await press(t, l.setupMobile);
        await press(t, l.setupServicesDetails);
        await capture('details');
      });
    }
  }
}
