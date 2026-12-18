import 'package:agent_app/src/l10n/localization.dart';

import 'dart:convert';

import 'package:geolocator/geolocator.dart';
import 'package:flutter/widgets.dart' show IconData;
import 'package:lucide_flutter/lucide_flutter.dart';

import 'feature.dart';

/// The phone's location, for the assistant. Asked only while the app runs and
/// only when the user turned it on; the OS permission prompt comes when it is
/// turned on, not when the assistant first asks.
class LocationFeature extends PlatformFeature {
  @override
  String get id => 'location';

  @override
  String get title => currentMessages.locationLocation;

  @override
  String get description => currentMessages.locationTheAssistantMayAskWhereThisDevice;

  @override
  IconData get icon => LucideIcons.mapPin;

  @override
  String? get unsupportedReason => currentMessages.locationLocationServicesAreOffOnThisDevice;

  @override
  Future<bool> isSupported() => Geolocator.isLocationServiceEnabled();

  @override
  Future<bool> setEnabled(bool enabled) async {
    if (!enabled) return false;
    var p = await Geolocator.checkPermission();
    if (p == LocationPermission.denied) p = await Geolocator.requestPermission();
    if (p == LocationPermission.deniedForever) {
      throw FeatureException(currentMessages.locationLocationPermissionIsBlockedAllowItFor);
    }
    return p == LocationPermission.whileInUse || p == LocationPermission.always;
  }

  @override
  DeviceToolSpec get tool => const DeviceToolSpec(
    description:
        'Current location of this device: latitude, longitude, accuracy in meters and when it was measured.',
    parameters: {
      'type': 'object',
      'properties': {
        'precise': {
          'type': 'boolean',
          'description': 'true for GPS accuracy (slower, more battery); false for an approximate fix',
        },
      },
    },
  );

  @override
  Future<String> call(Map<String, Object?> arguments) async {
    final p = await Geolocator.checkPermission();
    if (p != LocationPermission.whileInUse && p != LocationPermission.always) {
      throw FeatureException('location permission is not granted on the device');
    }
    final precise = arguments['precise'] == true;
    final pos = await Geolocator.getCurrentPosition(
      locationSettings: LocationSettings(
        accuracy: precise ? LocationAccuracy.high : LocationAccuracy.medium,
        timeLimit: const Duration(seconds: 30),
      ),
    );
    return jsonEncode({
      'latitude': pos.latitude,
      'longitude': pos.longitude,
      'accuracy_m': pos.accuracy.round(),
      'measured_at': pos.timestamp.toUtc().toIso8601String(),
    });
  }
}
