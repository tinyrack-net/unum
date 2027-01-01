import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'capture_fonts.dart';
import 'capture_scene.dart' show scene;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  for (final (name, size, theme, option) in [
    ('agent-read', const Size(1280, 800), ui.Brightness.light, 'Always allow this tool'),
    ('agent-read', const Size(390, 844), ui.Brightness.dark, 'Always allow this tool'),
    ('capsule-origin', const Size(1280, 800), ui.Brightness.dark, 'Always allow this destination'),
    ('capsule-origin', const Size(390, 844), ui.Brightness.light, 'Always allow this destination'),
  ]) {
    testWidgets('approval scope menu: $name $size $theme', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.platformDispatcher.platformBrightnessTestValue = theme;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      final key = GlobalKey();
      await tester.pumpWidget(RepaintBoundary(key: key, child: scene('chat.request.$name')));
      Future<void> settle() async {
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      await settle();
      final menu = find.descendant(of: find.byType(TRChatRequestCard), matching: find.byType(TRMenu));
      await tester.tap(find.descendant(of: menu, matching: find.byType(TRButton)).last);
      await settle();
      expect(find.text(option).hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      if (Platform.environment['APPROVAL_MENU_CAPTURES'] case final path?) {
        final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await tester.runAsync(() async {
          final image = await boundary.toImage();
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          image.dispose();
          await File('$path/$name-${size.width.toInt()}-${theme.name}.png')
              .writeAsBytes(data!.buffer.asUint8List());
        });
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    });
  }
}
