// Local scroll regression capture using the real app and the in-process demo.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/collection_viewport.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/demo/options.dart';
import 'package:unum_app/src/l10n/localization.dart';

import 'capture_fonts.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  for (final mobile in [false, true]) {
    for (final id in [
      'settings.files.browse',
      'settings.notes.browse',
      'settings.capsules',
      'settings.scheduled-tasks.browse',
    ]) {
      testWidgets('$id many scroll mobile=$mobile', (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 800);
        t.platformDispatcher.platformBrightnessTestValue = mobile ? ui.Brightness.dark : ui.Brightness.light;
        final session = Scenario.find(id)!.withFlags({DemoFlag.many}).create();
        final key = GlobalKey();
        await t.pumpWidget(
          RepaintBoundary(
            key: key,
            child: LocaleScope(
              notifier: LocaleController.preview(const Locale('en')),
              child: UnumApp(session: session),
            ),
          ),
        );
        for (var i = 0; i < 14; i++) {
          await t.pump(const Duration(milliseconds: 50));
        }
        final viewport = find.byType(CollectionContinuation).last;
        final controller = t.widget<CollectionContinuation>(viewport).controller;
        expect(controller.positions, hasLength(1));
        expect(find.descendant(of: viewport, matching: find.byType(TRScrollArea)), findsOneWidget);
        final p = controller.position;
        expect(p.maxScrollExtent, greaterThan(0));
        p.jumpTo(p.maxScrollExtent * .55);
        await t.pump();
        await t.pump(const Duration(milliseconds: 180));
        await t.pump(const Duration(milliseconds: 40));
        expect(p.pixels, greaterThan(0));
        expect(t.takeException(), isNull);
        final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await t.runAsync(() async {
          final image = await boundary.toImage();
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          image.dispose();
          final dir = await Directory('../out/scroll').create(recursive: true);
          await File('${dir.path}/$id-${mobile ? 'mobile-dark' : 'desktop-light'}.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
        });
        await t.pumpWidget(const SizedBox.shrink());
        await t.pump(const Duration(seconds: 16));
      });
    }
  }
}
