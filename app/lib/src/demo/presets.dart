import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Persist only user labels and the public, reproducible scenario parameters.
/// No session, transcript, form fields or credentials belong in this store.
class DemoPresets {
  static const _key = 'demo.presets.v1';
  static Future<Map<String, Uri>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final result = <String, Uri>{};
    for (final value in prefs.getStringList(_key) ?? const <String>[]) {
      try {
        if (jsonDecode(value) case [String name, String id, String flags]) {
          result[name] = Uri(queryParameters: {'demo': id, 'flags': flags});
        }
      } on FormatException {
        continue;
      }
    }
    return result;
  }

  static Future<bool> save(Map<String, Uri> entries) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.setStringList(_key, [
      for (final e in entries.entries)
        jsonEncode([e.key, e.value.queryParameters['demo'], e.value.queryParameters['flags'] ?? '']),
    ]);
  }
}
