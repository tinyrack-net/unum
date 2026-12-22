import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../shell_layout.dart';

bool get supportsMobilePreview =>
    !kIsWeb &&
    const {
      TargetPlatform.windows,
      TargetPlatform.linux,
      TargetPlatform.macOS,
    }.contains(defaultTargetPlatform);

/// Simulated OS geometry, not content padding. Routes must still opt into SafeArea.
class MobilePreview extends StatelessWidget {
  const MobilePreview({required this.enabled, required this.child, super.key});
  final ValueListenable<bool> enabled;
  final Widget child;
  static const statusHeight = TRMeasurements.previewStatusHeight,
      gestureHeight = TRMeasurements.previewGestureHeight;

  @override
  Widget build(BuildContext context) {
    if (!supportsMobilePreview) return child;
    return ValueListenableBuilder(
      valueListenable: enabled,
      child: child,
      builder: (context, on, child) {
        final media = MediaQuery.of(context);
        final view = media.viewPadding.copyWith(
          top: math.max(statusHeight, media.viewPadding.top),
          bottom: math.max(gestureHeight, media.viewPadding.bottom),
        );
        final simulated = media.copyWith(
          viewPadding: view,
          padding: media.padding.copyWith(
            top: math.max(0, view.top - media.viewInsets.top),
            bottom: math.max(0, view.bottom - media.viewInsets.bottom),
          ),
          systemGestureInsets: media.systemGestureInsets.copyWith(
            bottom: math.max(gestureHeight, media.systemGestureInsets.bottom),
          ),
        );
        // Keep the navigator and its overlays mounted when toggling.
        return MediaQuery(
          data: on ? simulated : media,
          child: Stack(
            fit: StackFit.expand,
            children: [
              child!,
              if (on) const IgnorePointer(child: ExcludeSemantics(child: _SystemBars())),
            ],
          ),
        );
      },
    );
  }
}

class _SystemBars extends StatelessWidget {
  const _SystemBars();
  @override
  Widget build(BuildContext context) {
    final color = context.tinyrackTheme.text;
    return Stack(
      children: [
        Positioned(
          top: 0,
          left: ShellLayout.previewStatusInset,
          right: ShellLayout.previewStatusInset,
          height: MobilePreview.statusHeight,
          child: IconTheme(
            data: IconThemeData(color: color, size: TRControlMetrics.compactIcon),
            child: Row(
              spacing: TRLayoutGap.toolbar,
              children: [
                Text(
                  '9:41',
                  textScaler: TextScaler.noScaling,
                  style: TextStyle(
                    inherit: false,
                    color: color,
                    fontSize: TRTypography.labelSize,
                    fontWeight: TRTypography.medium,
                  ),
                ),
                const Spacer(),
                const Icon(LucideIcons.signal),
                const Icon(LucideIcons.wifi),
                const Icon(LucideIcons.batteryFull, size: TRControlMetrics.largeIcon),
              ],
            ),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: ShellLayout.previewGestureBottom,
          child: Center(
            child: Container(
              width: TRMeasurements.previewGestureWidth,
              height: TRMeasurements.previewGestureThickness,
              decoration: BoxDecoration(color: color, borderRadius: const BorderRadius.all(TRRadii.full)),
            ),
          ),
        ),
      ],
    );
  }
}
