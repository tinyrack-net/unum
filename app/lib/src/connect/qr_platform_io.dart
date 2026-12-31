import 'package:flutter/foundation.dart';

// The native pairing transport is gated separately by nativePairFlow.
bool get supportsConnectCamera =>
    defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS;
