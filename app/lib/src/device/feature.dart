import 'package:flutter/widgets.dart';

/// Something this device can do for the user or the assistant, shown as one
/// row in Settings → This device.
///
/// A feature is either
/// * a **capability**: a short tool the assistant may call while the app
///   runs ([tool] is not null), e.g. the phone's location; or
/// * an **app behavior**: e.g. stay in the tray, start at sign-in.
///
/// Features are registered per platform in `features.dart`. The settings page
/// is drawn from the registry, so adding a feature never touches the page or
/// the server.
abstract class PlatformFeature {
  /// Stable id, also the preference key. For a capability, the tool name the
  /// server sees (`device_<id>` for the agent).
  String get id;

  String get title;

  String get description;

  IconData get icon;

  /// Shown when [isSupported] is false (e.g. "needs location services").
  String? get unsupportedReason => null;

  /// Whether this device can offer it at all.
  Future<bool> isSupported() async => true;

  /// Default when the user never chose.
  bool get defaultEnabled => false;

  /// Turns it on or off. May ask the OS for permission first; returns the
  /// state that actually took effect (false when permission was refused).
  Future<bool> setEnabled(bool enabled) async => enabled;

  /// Read-only override for settings whose source of truth is the OS.
  Future<bool> initialEnabled(bool stored) async => stored;

  /// Applies the stored choice at startup.
  Future<void> apply(bool enabled) async {}

  /// The tool the assistant gets, or null for app behaviors.
  DeviceToolSpec? get tool => null;

  /// Runs the tool. Errors are reported to the assistant as text.
  Future<String> call(Map<String, Object?> arguments) async => throw UnsupportedError('$id has no tool');
}

/// Mirrors `proto::device::DeviceTool`.
class DeviceToolSpec {
  const DeviceToolSpec({
    required this.description,
    this.parameters = const {'type': 'object', 'properties': {}},
  });

  final String description;
  final Map<String, Object?> parameters;
}

/// A feature the user must act on (permission refused, OS setting off).
class FeatureException implements Exception {
  FeatureException(this.message);
  final String message;

  @override
  String toString() => message;
}
