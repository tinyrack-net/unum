import 'package:flutter/widgets.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

/// Unum's single control policy. Leave uiSize unset on ordinary form controls.
/// Small visual glyphs are not action sizes; use TRVisualSize for those.
abstract final class UnumSize {
  static const desktopForm = TRUiSize.lg;
  static const desktopChrome = TRUiSize.md;
  static const touch = TRUiSize.xl;

  /// Chat actions, file filters and section commands follow input density.
  static TRUiSize secondary(BuildContext context) => TRUiDensityScope.secondaryActionSize(context);

  /// The shell uses its own drawer breakpoint. Keep hidden action slots,
  /// loading rows and live menus on the same rail.
  static TRUiSize navigation({required bool mobile}) => mobile ? touch : desktopChrome;
  static TRUiSize project({required bool mobile}) => mobile ? touch : desktopForm;

  /// The queue, location menu and composer must step down together.
  static TRUiSize composer(BuildContext context) => TRUiDensityScope.resolveSize(context, null).compactStep;
  // Queue commands share the compact desktop rail, but a standalone sheet
  // has no composer hit expansion and must retain full-size touch controls.
  static TRUiSize queueAction(BuildContext context) =>
      TRAppShellBreakpoint.sm.isMobile(MediaQuery.sizeOf(context).width) ? touch : composer(context);
  static TRUiSize searchTabs({required bool mobile}) => mobile ? touch.compactStep : desktopChrome;
  static double get previewGlyph => TRControlMetrics.heightOf(touch);
}
