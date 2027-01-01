import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'capture_fonts.dart';
import 'capture_gallery.dart';
import 'capture_scene.dart' show scene;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  for (final spec in jsonDecode(Platform.environment['CAPTURE_SPECS']!) as List) {
    testWidgets(spec['file'], (tester) async {
      final previous = debugDefaultTargetPlatformOverride;
      if (spec['touch'] case final bool touch) {
        debugDefaultTargetPlatformOverride = touch ? TargetPlatform.android : TargetPlatform.windows;
        addTearDown(() => debugDefaultTargetPlatformOverride = previous);
      }
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(spec['width'].toDouble(), spec['height'].toDouble());
      tester.platformDispatcher.platformBrightnessTestValue = spec['theme'] == 'dark'
          ? ui.Brightness.dark
          : ui.Brightness.light;
      final key = GlobalKey();
      final String name = spec['scene'];
      final gallery = galleryScenes.contains(name);
      final child = gallery ? (await tester.runAsync(() => galleryScene(name)))! : scene(name);
      await tester.pumpWidget(RepaintBoundary(key: key, child: child));
      // Streaming and skeleton scenes intentionally never settle.
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      if (gallery) await settleGallery(tester, name);
      final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        await File(spec['file']).writeAsBytes(data!.buffer.asUint8List());
      });
      await tester.pumpWidget(const SizedBox.shrink());
      // Pending demo reads still have a transport deadline after disposal.
      await tester.pump(const Duration(seconds: 16));
    });
  }
}
