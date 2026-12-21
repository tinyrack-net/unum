import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:pasteboard/pasteboard.dart';

import 'attachments.dart';

VoidCallback listen(DraftAttachments? Function() target) => () {};

Future<List<XFile>> readFiles() async {
  if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
    final paths = await Pasteboard.files();
    if (paths.isNotEmpty) {
      final files = <XFile>[];
      for (final path in paths) {
        if (await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.file) {
          throw const FormatException('Not a regular file');
        }
        files.add(XFile(path));
      }
      return files;
    }
  }
  final bytes = await Pasteboard.image;
  return bytes == null ? [] : [await imageFile(bytes)];
}

Future<XFile> imageFile(Uint8List bytes) async {
  // pasteboard on Windows returns a BMP, not PNG. Use the engine codec
  // rather than encoding millions of pixels on the Dart UI isolate.
  final type = switch (bytes) {
    [137, 80, 78, 71, 13, 10, 26, 10, ...] => 'png',
    [255, 216, 255, ...] => 'jpeg',
    [71, 73, 70, 56, ...] => 'gif',
    [82, 73, 70, 70, _, _, _, _, 87, 69, 66, 80, ...] => 'webp',
    _ => null,
  };
  if (type == null) {
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      final image = (await codec.getNextFrame()).image;
      try {
        final encoded = await image.toByteData(format: ui.ImageByteFormat.png);
        bytes = encoded!.buffer.asUint8List(encoded.offsetInBytes, encoded.lengthInBytes);
      } finally {
        image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }
  final ext = type ?? 'png';
  // Native XFile derives its name from path even for in-memory files.
  return XFile.fromData(bytes, path: screenshotName(ext), mimeType: 'image/$ext');
}
