import 'dart:convert';

import 'package:flutter/services.dart';

// Geometry assertions must use the same font metrics as captures, not Ahem.
Future<void> loadCaptureFonts() async {
  final manifest = jsonDecode(await rootBundle.loadString('FontManifest.json')) as List;
  for (final family in manifest) {
    final loader = FontLoader(family['family']);
    for (final font in family['fonts']) {
      loader.addFont(rootBundle.load(font['asset']));
    }
    await loader.load();
  }
}
