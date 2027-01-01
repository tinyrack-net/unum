import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'density_pointer.dart' if (dart.library.js_interop) 'density_pointer_web.dart';

enum DensityMode { auto, standard, comfortable }

/// A device preference, independent of the current account and server.
class DensityPreferences extends ValueNotifier<DensityMode> {
  DensityPreferences(this._prefs) : super(_resolve(_prefs?.get(_key)));

  static const _key = 'appearance.density';
  final SharedPreferences? _prefs;

  static DensityMode _resolve(Object? saved) =>
      DensityMode.values.where((mode) => mode.name == saved).firstOrNull ?? DensityMode.auto;

  Future<void> select(DensityMode mode) async {
    value = mode;
    if (mode == DensityMode.auto) {
      await _prefs?.remove(_key);
    } else {
      await _prefs?.setString(_key, mode.name);
    }
  }
}

class DensityPreferencesScope extends InheritedNotifier<DensityPreferences> {
  const DensityPreferencesScope({required super.notifier, required super.child, super.key});

  static DensityPreferences? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DensityPreferencesScope>()?.notifier;

  static DensityMode modeOf(BuildContext context) => maybeOf(context)?.value ?? DensityMode.auto;
}

bool touchEnvironment(BuildContext context) =>
    coarsePointer ??
    switch (Theme.of(context).platform) {
      TargetPlatform.android || TargetPlatform.iOS => true,
      _ => false,
    };
