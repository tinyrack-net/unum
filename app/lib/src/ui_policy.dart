import 'package:flutter/widgets.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'density_preferences.dart';

/// Viewport policy. Component fit still belongs to local layout constraints.
/// A density override never changes how a command opens or how it is reached.
class AppUiPolicy {
  const AppUiPolicy({required this.viewport, required this.touch, required this.mode});
  factory AppUiPolicy.of(BuildContext context) => AppUiPolicy(
    viewport: MediaQuery.sizeOf(context),
    touch: touchEnvironment(context),
    mode: DensityPreferencesScope.modeOf(context),
  );

  final Size viewport;
  final bool touch;
  final DensityMode mode;
  bool get comfortable => switch (mode) {
    DensityMode.auto => touch,
    DensityMode.comfortable => true,
    DensityMode.standard => false,
  };

  // Rotating a phone should not pin navigation beside the conversation.
  bool get shortTouchLandscape =>
      touch && viewport.width > viewport.height && viewport.height < TRBreakpoints.compact;
  TRAppShellBreakpoint get shellBreakpoint =>
      shortTouchLandscape ? TRAppShellBreakpoint.lg : TRAppShellBreakpoint.sm;
  // The extra width from hiding navigation belongs to the active viewer,
  // not to another split beside the conversation.
  bool get singleWorkspace => shortTouchLandscape && drawer;
  bool get drawer => shellBreakpoint.isMobile(viewport.width);

  /// On a medium window the overlaid drawer can afford a longer project
  /// name beside two commands. A pinned sidebar must leave room for chat.
  double get sidebarWidth {
    if (!drawer) return TRMeasurements.sidebarCompactWidth;
    if (viewport.width < TRBreakpoints.compact) return double.infinity;
    return TRMeasurements.measureXl;
  }

  // Prefer an anchored surface on short landscape viewports. Ignore the IME:
  // bringing up the keyboard must not replace an editor or lose its draft.
  bool get useSheet =>
      touch && viewport.width < TRBreakpoints.compact && viewport.height >= TRBreakpoints.compact;
}
