import 'ui_policy.dart';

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

  static TRUiSize navigation(BuildContext context) => secondary(context);
  static TRUiSize project(BuildContext context) => TRUiDensityScope.resolveSize(context, null);
  static TRUiSize composer(BuildContext context) => TRUiDensityScope.resolveSize(context, null).compactStep;
  static TRUiSize queueAction(BuildContext context) =>
      AppUiPolicy.of(context).touch ? touch : composer(context);
  static TRUiSize searchTabs(BuildContext context) => secondary(context);
  static double get previewGlyph => TRControlMetrics.heightOf(touch);
}
