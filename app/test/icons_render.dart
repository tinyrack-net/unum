// Renders the app icons from the in-app logo mark (sparkles on the primary
// color), so desktop, tray and mobile icons match the app.
//
//   flutter test test/icons_render.dart
//
// Not part of the normal test run (name does not end in _test.dart).
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';

const _primary = Color(0xff1d4ed8);

Future<Uint8List> _render(int size, {bool rounded = true, double glyph = 0.56, Color? background}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final s = size.toDouble();
  final paint = Paint()..color = background ?? _primary;
  if (rounded) {
    canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(0, 0, s, s), Radius.circular(s * 0.22)), paint);
  } else {
    canvas.drawRect(Rect.fromLTWH(0, 0, s, s), paint);
  }
  final icon = LucideIcons.sparkles;
  final tp = TextPainter(
    text: TextSpan(
      text: String.fromCharCode(icon.codePoint),
      style: TextStyle(
        fontFamily: icon.fontFamily,
        package: icon.fontPackage,
        fontSize: s * glyph,
        color: Colors.white,
      ),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  tp.paint(canvas, Offset((s - tp.width) / 2, (s - tp.height) / 2));
  final image = await recorder.endRecording().toImage(size, size);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

/// A Windows .ico holding PNG images.
Uint8List _ico(List<(int, Uint8List)> images) {
  final b = BytesBuilder();
  final header = ByteData(6)
    ..setUint16(0, 0, Endian.little)
    ..setUint16(2, 1, Endian.little)
    ..setUint16(4, images.length, Endian.little);
  b.add(header.buffer.asUint8List());
  var offset = 6 + 16 * images.length;
  for (final (size, png) in images) {
    final e = ByteData(16)
      ..setUint8(0, size >= 256 ? 0 : size)
      ..setUint8(1, size >= 256 ? 0 : size)
      ..setUint16(4, 1, Endian.little)
      ..setUint16(6, 32, Endian.little)
      ..setUint32(8, png.length, Endian.little)
      ..setUint32(12, offset, Endian.little);
    b.add(e.buffer.asUint8List());
    offset += png.length;
  }
  for (final (_, png) in images) {
    b.add(png);
  }
  return b.toBytes();
}

void main() {
  testWidgets('render icons', (tester) async {
    await tester.runAsync(() async {
      // The test environment does not load package fonts by itself.
      final font = File(
        '${Platform.environment['HOME']}/.pub-cache/hosted/pub.dev/lucide_flutter-1.94.0/assets/lucide.ttf',
      );
      final loader = FontLoader('packages/lucide_flutter/LucideIcons')
        ..addFont(font.readAsBytes().then(ByteData.sublistView));
      await loader.load();

      Future<void> write(String path, Uint8List bytes) async {
        await File(path).create(recursive: true);
        await File(path).writeAsBytes(bytes);
      }

      // Tray: small, plain mark.
      await write('assets/icons/tray.png', await _render(64, glyph: 0.62));
      await write('assets/icons/app.png', await _render(512));
      // Web.
      await write('web/favicon.png', await _render(64));
      await write('web/icons/Icon-192.png', await _render(192));
      await write('web/icons/Icon-512.png', await _render(512));
      await write('web/icons/Icon-maskable-192.png', await _render(192, rounded: false, glyph: 0.42));
      await write('web/icons/Icon-maskable-512.png', await _render(512, rounded: false, glyph: 0.42));
      // Windows.
      final sizes = [16, 24, 32, 48, 64, 256];
      await write(
        'windows/runner/resources/app_icon.ico',
        _ico([for (final s in sizes) (s, await _render(s))]),
      );
      // Android launcher (legacy square icons).
      const densities = {'mdpi': 48, 'hdpi': 72, 'xhdpi': 96, 'xxhdpi': 144, 'xxxhdpi': 192};
      for (final MapEntry(key: d, value: s) in densities.entries) {
        await write('android/app/src/main/res/mipmap-$d/ic_launcher.png', await _render(s));
      }
    });
  });
}
